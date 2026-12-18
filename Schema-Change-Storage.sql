-- ----------------------------------------------------------------------------
-- ===== SCHEMA CHANGE STORAGE - INSTRUCTIONS ===== --
-- Run this script in the database you want schema changes stored.
-- It can be a single database or multiple.
-- If it's single, all databases transmit their changes there.
-- If it's multiple, then each one stores only its own changes.
-- ----------------------------------------------------------------------------

/*
	-- ===== Rollback changes ===== --
	disable trigger [t_SchemaChange] on database;
	-- enable trigger [t_SchemaChange] on database;
	drop trigger if exists [t_SchemaChange] on database;
	drop proc if exists [SchemaChange].[p_Save];
	drop proc if exists [SchemaChange].[p_StatusReport];
	drop view if exists [SchemaChange].[v_SchemaChange];
	-- DANGER: do not drop the SchemaChange tables. Loss of data!
*/

-- disable the trigger so that it doesn't fire while running this script.
if exists (select * from sys.triggers where name = 't_SchemaChange' and parent_class_desc = 'DATABASE')
	disable trigger [t_SchemaChange] on database;

if SCHEMA_ID('SchemaChange') is null exec ('create schema [SchemaChange] authorization [dbo]');

if OBJECT_ID('[SchemaChange].[User]') is null
	create table [SchemaChange].[User] (
		UserID int not null identity constraint PK_SchemaChange_User primary key,
		LoginName sysname not null,
		UserName sysname not null,
		constraint UX_SchemaChange_User unique (LoginName, UserName)
	);

if OBJECT_ID('[SchemaChange].[Object]') is null
	create table [SchemaChange].[Object] (
		ObjectID int not null identity constraint PK_SchemaChange_Object primary key,
		ServerName sysname not null,
		DatabaseName sysname not null,
		ObjectName sysname not null,
		constraint UX_SchemaChange_Object unique (ServerName, DatabaseName, ObjectName)
	);

if OBJECT_ID('[SchemaChange].[Event]') is null
	create table [SchemaChange].[Event] (
		EventID int not null identity
			constraint PK_SchemaChange_Event primary key,
		TriggerEventType int not null,
		PostTime datetime2(2) not null, -- local
		UserID int not null
			constraint FK_SchemaChange_UserID
			references [SchemaChange].[User] (UserID),
		ObjectID int not null
			constraint FK_SchemaChange_ObjectID
			references [SchemaChange].[Object] (ObjectID),
		AlterTableActionList xml not null,
		CommandText nvarchar(MAX)
	);
go

-- ----------------------------------------------------------------------------
-- SELECT TOP 5 * FROM [SchemaChange].[v_SchemaChange] ORDER BY 1 DESC
CREATE OR ALTER VIEW [SchemaChange].[v_SchemaChange] AS
	SELECT
		e.EventID,
		e.PostTime,
		u.LoginName,
		u.UserName,
		tet.[TYPE_NAME] AS TriggerEventTypeName,
		o.DatabaseName,
		o.ObjectName,
		e.CommandText,
		e.AlterTableActionList
	FROM [SchemaChange].[Event] e
	JOIN sys.trigger_event_types tet ON e.TriggerEventType = tet.[type]
	JOIN [SchemaChange].[USER] u ON e.UserID = u.UserID
	JOIN [SchemaChange].[Object] o ON e.ObjectID = o.ObjectID;
GO

-- ----------------------------------------------------------------------------
-- Reports on the status of the schema change and schema validation features.
--     EXEC [SchemaChange].[p_StatusReport];
CREATE OR ALTER PROC [SchemaChange].[p_StatusReport] AS
	-- CREATE the transmission temp TABLE.
	SELECT TOP 0 DB_ID() AS DatabaseID, *
	INTO #transmission
	FROM sys.triggers
	CROSS apply sys.dm_sql_referenced_entities([name], 'DATABASE_DDL_TRIGGER');

	-- Insert transmission data.
	INSERT #transmission
	EXEC sp_MSforeachdb 'USE ?; 
		SELECT DB_ID(), *
		FROM sys.triggers
		CROSS apply sys.dm_sql_referenced_entities([name], ''DATABASE_DDL_TRIGGER'');';

	-- ========================================================================

	-- Create objects temp table.
	CREATE TABLE #objects (DatabaseID INT, ObjectName sysname, TypeDesc sysname);

	-- Insert procs, tables and such.
	INSERT #objects
	EXEC sp_MSforeachdb 'USE ?; 
		SELECT DB_ID(), CONCAT_WS(''.'', SCHEMA_NAME(SCHEMA_ID), name), type_desc
		FROM sys.objects
		WHERE OBJECT_SCHEMA_NAME(OBJECT_ID) IN (''SchemaValidation'', ''SchemaChange'')
			AND parent_object_id = 0;';

	-- ========================================================================

	-- Create a table variable for database types.
	DECLARE @DatabaseTypes TABLE (ObjectName sysname UNIQUE, TypeDesc sysname, DatabaseType sysname);

	-- These objects determine the type OF DATABASE.
	INSERT @DatabaseTypes VALUES
		('SchemaChange.Object', 'USER_TABLE', 'Storage'),
		('SchemaChange.USER', 'USER_TABLE', 'Storage'),
		('SchemaChange.Event', 'USER_TABLE', 'Storage'),
		('SchemaChange.v_SchemaChange', 'VIEW', 'Storage'),
		('SchemaChange.p_Save', 'SQL_STORED_PROCEDURE', 'Storage'),
		('SchemaChange.p_StatusReport', 'SQL_STORED_PROCEDURE', 'Storage'),
		('SchemaValidation.RULE', 'USER_TABLE', 'Validation'),
		('SchemaValidation.f_StatusID', 'SQL_SCALAR_FUNCTION', 'Validation'),
		('SchemaValidation.p_SetExpectedResultsToLatest', 'SQL_STORED_PROCEDURE', 'Validation'),
		('SchemaValidation.p_SetRule', 'SQL_STORED_PROCEDURE', 'Validation'),
		('SchemaValidation.p_ValidateRule', 'SQL_STORED_PROCEDURE', 'Validation'),
		('SchemaValidation.p_ValidateSchema', 'SQL_STORED_PROCEDURE', 'Validation'),
		('SchemaValidation.p_GetTableFromXML', 'SQL_STORED_PROCEDURE', 'Validation'),
		('SchemaValidation.p_GetResults', 'SQL_STORED_PROCEDURE', 'Validation');

	-- ========================================================================

	-- Create rules table.
	CREATE TABLE #rules (DatabaseID INT, RuleCount INT);

	-- Insert the the number of rules per database.
	INSERT #rules
	EXEC sp_MSforeachdb 'USE ?; 
		SELECT DB_ID(), ROWS 
		FROM sys.partitions 
		WHERE OBJECT_ID = OBJECT_ID(''SchemaValidation.RULE'') AND index_id = 1;';


	-- ========================================================================

	WITH 
		DatabaseTypes AS (
			SELECT DISTINCT 
				o.DatabaseID, 
				ISNULL(t.DatabaseType, 'Invalid') AS DatabaseType
			FROM #objects o
			LEFT JOIN @DatabaseTypes t ON o.ObjectName = t.ObjectName AND o.TypeDesc = t.TypeDesc
		), 
		TypeList AS (
			SELECT DatabaseID
				, STRING_AGG(DatabaseType, ', ') WITHIN GROUP (ORDER BY DatabaseType) AS DatabaseType
			FROM DatabaseTypes
			GROUP BY DatabaseID
		)
	SELECT d.[name] AS DatabaseName
		, IIF(d.owner_sid = 0x01, 1, 0) AS IsSystemDB
		, d.[compatibility_level] AS Compatibility
		, ISNULL(l.DatabaseType, '') AS DatabaseType
		, ISNULL(p.RuleCount, 0) AS RuleCount
		, CHOOSE(ISNULL(e.is_disabled + 1, 3), 'Active', 'Disabled', 'NOT Installed') AS TransmissionStatus
		, ISNULL(e.[name], '') AS DatabaseTrigger
		, ISNULL(e.referenced_database_name, '') AS StorageDatabaseName
		, CONCAT_WS('.', e.referenced_schema_name, e.referenced_entity_name) AS StorageProc
	FROM sys.databases d
	LEFT JOIN TypeList l ON d.database_id = l.DatabaseID
	LEFT JOIN #rules p ON d.database_id = p.DatabaseID
	LEFT JOIN #transmission e ON d.database_id = e.DatabaseID
	ORDER BY IsSystemDB, d.[name];
GO

-- ----------------------------------------------------------------------------
-- This proc gets called by a database trigger in various databases.
-- Those triggers are fired by schema changes.
-- This proc records the schema change event in a set of tables.
CREATE OR ALTER PROC [SchemaChange].[p_Save] 
	@DatabaseName sysname,
	@EventData xml
AS
	SET NOCOUNT ON;

	DECLARE
		@TriggerEventTypeName nvarchar(64),
		@PostTime datetime2(2),
		@LoginName sysname,
		@UserName sysname,
		@SchemaName sysname,
		@ObjectName sysname,
		@AlterTableActionList xml,
		@CommandText nvarchar(MAX);

	-- Use the node function to parse the event XML.
	SELECT
		@TriggerEventTypeName = c.value('EventType[1]', 'nvarchar(64)'),
		@PostTime = c.value('PostTime[1]', 'datetime2(2)'),
		@LoginName = c.value('LoginName[1]', 'sysname'),
		@UserName = c.value('UserName[1]', 'sysname'),
		@SchemaName = c.value('SchemaName[1]', 'sysname'),
		@ObjectName = c.value('ObjectName[1]', 'sysname'),
		@AlterTableActionList = c.query('AlterTableActionList/*'),
		@CommandText = c.value('(TSQLCommand/CommandText)[1]', 'nvarchar(MAX)')
	FROM @EventData.nodes('EVENT_INSTANCE') t(c);

	SET @ObjectName = CONCAT(@SchemaName + '.', @ObjectName);

	-- Normalize the data into 3 tables.
	INSERT [SchemaChange].[USER] (LoginName, UserName)
	SELECT @LoginName, @UserName
	EXCEPT
	SELECT LoginName, UserName 
	FROM [SchemaChange].[USER] WITH (HOLDLOCK, UPDLOCK); 
	-- HOLDLOCK and UPDLOCK prevent deadlocks when using INSERT EXCEPT.

	INSERT [SchemaChange].[Object] (ServerName, DatabaseName, ObjectName)
	SELECT @@SERVERNAME, @DatabaseName, @ObjectName
	EXCEPT
	SELECT ServerName, DatabaseName, ObjectName
	FROM [SchemaChange].[Object] WITH (HOLDLOCK, UPDLOCK);

	INSERT [SchemaChange].[Event] (
		TriggerEventType,
		PostTime,
		UserID,
		ObjectID,
		AlterTableActionList,
		CommandText
	)
	SELECT
		t.[type] AS TriggerEventType,
		@PostTime,
		u.UserID,
		o.ObjectID,
		@AlterTableActionList,
		@CommandText
	FROM sys.trigger_event_types t
	CROSS JOIN [SchemaChange].[USER] u
	CROSS JOIN [SchemaChange].[Object] o
	WHERE t.[TYPE_NAME] = @TriggerEventTypeName
		AND u.LoginName = @LoginName 
		AND u.UserName = @UserName
		AND o.ServerName = @@SERVERNAME
		AND o.DatabaseName = @DatabaseName
		AND o.ObjectName = @ObjectName;

	RETURN SCOPE_IDENTITY();
go

-- re-enable the trigger now that this script is complete.
if exists (select * from sys.triggers where name = 't_SchemaChange' and parent_class_desc = 'DATABASE')
	enable trigger [t_SchemaChange] on database;
go

select name as ObjectName, 
	type_desc, 
	modify_date,
	round(DATEDIFF(SECOND, modify_date, SYSDATETIME()) / 60e0, 1) as Mins
from sys.objects
where OBJECT_SCHEMA_NAME(object_id) = 'SchemaChange'
	and parent_object_id = 0
order by type_desc, name;

