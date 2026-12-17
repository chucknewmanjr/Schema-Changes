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
	drop view if exists [SchemaChange].[v_SchemaChange];
	drop proc if exists [SchemaChange].[p_Save];
	drop proc if exists [SchemaChange].[p_StatusReport];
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
create or alter view [SchemaChange].[v_SchemaChange] as
	SELECT
		e.EventID,
		e.PostTime,
		u.LoginName,
		u.UserName,
		tet.[type_name] as TriggerEventTypeName,
		o.DatabaseName,
		o.ObjectName,
		e.CommandText,
		e.AlterTableActionList
	FROM [SchemaChange].[Event] e
	join sys.trigger_event_types tet on e.TriggerEventType = tet.[type]
	join [SchemaChange].[User] u on e.UserID = u.UserID
	join [SchemaChange].[Object] o on e.ObjectID = o.ObjectID;
go

-- ----------------------------------------------------------------------------
-- Reports on the status of the schema change and schema validation features.
--     EXEC [SchemaChange].[p_StatusReport];
create or ALTER proc [SchemaChange].[p_StatusReport] as
	-- Create the transmission temp table.
	select top 0 DB_ID() as DatabaseID, *
	into #transmission
	from sys.triggers
	cross apply sys.dm_sql_referenced_entities([name], 'DATABASE_DDL_TRIGGER');

	-- Insert transmission data.
	insert #transmission
	exec sp_MSforeachdb 'use ?; 
		select DB_ID(), *
		from sys.triggers
		cross apply sys.dm_sql_referenced_entities([name], ''DATABASE_DDL_TRIGGER'');';

	-- ========================================================================

	-- Create objects temp table.
	create table #objects (DatabaseID int, ObjectName sysname, TypeDesc sysname);

	-- Insert procs, tables and such.
	insert #objects
	exec sp_MSforeachdb 'use ?; 
		select db_id(), CONCAT_WS(''.'', SCHEMA_NAME(schema_id), name), type_desc
		from sys.objects
		where OBJECT_SCHEMA_NAME(object_id) in (''SchemaValidation'', ''SchemaChange'')
			and parent_object_id = 0;';

	-- ========================================================================

	-- Create a table variable for database types.
	declare @DatabaseTypes table (ObjectName sysname unique, TypeDesc sysname, DatabaseType sysname);

	-- These objects determine the type of database.
	insert @DatabaseTypes values
		('SchemaChange.Object', 'USER_TABLE', 'Storage'),
		('SchemaChange.User', 'USER_TABLE', 'Storage'),
		('SchemaChange.Event', 'USER_TABLE', 'Storage'),
		('SchemaChange.v_SchemaChange', 'VIEW', 'Storage'),
		('SchemaChange.p_Save', 'SQL_STORED_PROCEDURE', 'Storage'),
		('SchemaChange.p_StatusReport', 'SQL_STORED_PROCEDURE', 'Storage'),
		('SchemaValidation.Rule', 'USER_TABLE', 'Validation'),
		('SchemaValidation.f_StatusID', 'SQL_SCALAR_FUNCTION', 'Validation'),
		('SchemaValidation.p_SetExpectedResultsToLatest', 'SQL_STORED_PROCEDURE', 'Validation'),
		('SchemaValidation.p_SetRule', 'SQL_STORED_PROCEDURE', 'Validation'),
		('SchemaValidation.p_ValidateRule', 'SQL_STORED_PROCEDURE', 'Validation'),
		('SchemaValidation.p_ValidateSchema', 'SQL_STORED_PROCEDURE', 'Validation'),
		('SchemaValidation.p_GetTableFromXML', 'SQL_STORED_PROCEDURE', 'Validation'),
		('SchemaValidation.p_GetResults', 'SQL_STORED_PROCEDURE', 'Validation');

	-- ========================================================================

	-- Create rules table.
	create table #rules (DatabaseID int, RuleCount int);

	-- Insert the the number of rules per database.
	insert #rules
	exec sp_MSforeachdb 'use ?; 
		select DB_ID(), rows 
		from sys.partitions 
		where object_id = OBJECT_ID(''SchemaValidation.Rule'') and index_id = 1;';


	-- ========================================================================

	with 
		DatabaseTypes as (
			select distinct 
				o.DatabaseID, 
				ISNULL(t.DatabaseType, 'Invalid') as DatabaseType
			from #objects o
			left join @DatabaseTypes t on o.ObjectName = t.ObjectName and o.TypeDesc = t.TypeDesc
		), 
		TypeList as (
			select DatabaseID
				, STRING_AGG(DatabaseType, ', ') within group (order by DatabaseType) as DatabaseType
			from DatabaseTypes
			group by DatabaseID
		)
	select d.[name] as DatabaseName
		, IIF(d.owner_sid = 0x01, 1, 0) as IsSystemDB
		, d.[compatibility_level] as Compatibility
		, isnull(l.DatabaseType, '') as DatabaseType
		, isnull(p.RuleCount, 0) as RuleCount
		, CHOOSE(ISNULL(e.is_disabled + 1, 3), 'Active', 'Disabled', 'Not Installed') as TransmissionStatus
		, isnull(e.[name], '') as DatabaseTrigger
		, isnull(e.referenced_database_name, '') as StorageDatabaseName
		, CONCAT_WS('.', e.referenced_schema_name, e.referenced_entity_name) as StorageProc
	from sys.databases d
	left join TypeList l on d.database_id = l.DatabaseID
	left join #rules p on d.database_id = p.DatabaseID
	left join #transmission e on d.database_id = e.DatabaseID
	order by IsSystemDB, d.[name];
go

-- ----------------------------------------------------------------------------
-- This proc gets called by a database trigger in various databases.
-- Those triggers are fired by schema changes.
-- This proc records the schema change event in a set of tables.
create or alter proc [SchemaChange].[p_Save] 
	@DatabaseName sysname,
	@EventData xml
as
	set nocount on;

	declare
		@TriggerEventTypeName nvarchar(64),
		@PostTime datetime2(2),
		@LoginName sysname,
		@UserName sysname,
		@SchemaName sysname,
		@ObjectName sysname,
		@AlterTableActionList xml,
		@CommandText nvarchar(MAX);

	-- Use the node function to parse the event XML.
	select
		@TriggerEventTypeName = c.value('EventType[1]', 'nvarchar(64)'),
		@PostTime = c.value('PostTime[1]', 'datetime2(2)'),
		@LoginName = c.value('LoginName[1]', 'sysname'),
		@UserName = c.value('UserName[1]', 'sysname'),
		@SchemaName = c.value('SchemaName[1]', 'sysname'),
		@ObjectName = c.value('ObjectName[1]', 'sysname'),
		@AlterTableActionList = c.query('AlterTableActionList/*'),
		@CommandText = c.value('(TSQLCommand/CommandText)[1]', 'nvarchar(MAX)')
	from @EventData.nodes('EVENT_INSTANCE') t(c);

	set @ObjectName = CONCAT(@SchemaName + '.', @ObjectName);

	-- Normalize the data into 3 tables.
	insert [SchemaChange].[User] (LoginName, UserName)
	select @LoginName, @UserName
	except
	select LoginName, UserName 
	from [SchemaChange].[User] WITH (HOLDLOCK, UPDLOCK); 
	-- HOLDLOCK and UPDLOCK prevent deadlocks when using INSERT EXCEPT.

	insert [SchemaChange].[Object] (ServerName, DatabaseName, ObjectName)
	select @@SERVERNAME, @DatabaseName, @ObjectName
	except
	select ServerName, DatabaseName, ObjectName
	from [SchemaChange].[Object] WITH (HOLDLOCK, UPDLOCK);

	insert [SchemaChange].[Event] (
		TriggerEventType,
		PostTime,
		UserID,
		ObjectID,
		AlterTableActionList,
		CommandText
	)
	select
		t.[type] as TriggerEventType,
		@PostTime,
		u.UserID,
		o.ObjectID,
		@AlterTableActionList,
		@CommandText
	from sys.trigger_event_types t
	cross join [SchemaChange].[User] u
	cross join [SchemaChange].[Object] o
	where t.[type_name] = @TriggerEventTypeName
		and u.LoginName = @LoginName 
		and u.UserName = @UserName
		and o.ServerName = @@SERVERNAME
		and o.DatabaseName = @DatabaseName
		and o.ObjectName = @ObjectName;

	return SCOPE_IDENTITY();
go

-- re-enable the trigger now that this script is complete.
if exists (select * from sys.triggers where name = 't_SchemaChange' and parent_class_desc = 'DATABASE')
	enable trigger [t_SchemaChange] on database;
go


