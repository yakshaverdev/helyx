defmodule Helyx.Hub.Store.SQLite.Schema do
  @moduledoc false

  @subscriptions """
  CREATE TABLE subscriptions (
    id TEXT PRIMARY KEY,
    owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    session_id TEXT NOT NULL,
    template TEXT NOT NULL,
    label TEXT NOT NULL DEFAULT '',
    secret TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    last_at INTEGER,
    last_outcome TEXT CHECK (last_outcome IN ('delivered', 'missed', 'refused', 'unconfirmed')),
    token_id TEXT
  ) STRICT;
  CREATE INDEX subscriptions_owner ON subscriptions (owner);
  CREATE INDEX subscriptions_session ON subscriptions (session_id);
  """

  @peers """
  CREATE TABLE peers (
    name TEXT NOT NULL,
    kind TEXT NOT NULL CHECK (kind IN ('hands', 'client')),
    public_key BLOB NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (kind, name)
  ) STRICT;
  """

  # Inbox triage columns of a record (docs/features/hub.md, "Inbox"); times are Unix seconds.
  @inbox """
  ALTER TABLE records ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0 CHECK (pinned IN (0, 1));
  ALTER TABLE records ADD COLUMN snoozed_until INTEGER;
  ALTER TABLE records ADD COLUMN settled_at INTEGER;
  ALTER TABLE records ADD COLUMN archived_at INTEGER;
  ALTER TABLE records ADD COLUMN last_read_seq INTEGER NOT NULL DEFAULT 0 CHECK (last_read_seq >= 0);
  UPDATE records SET archived_at = updated_at WHERE archived = 1;
  """

  # A short icon name or glyph of a project, at most 64 bytes (`Helyx.Hub.Params`).
  @project_icon "icon TEXT CHECK (length(CAST(icon AS BLOB)) BETWEEN 1 AND 64)"

  # The local wall-clock rule of a schedule (`Helyx.Hub.Schedules.next_local_run/3`): an IANA
  # zone, an "HH:MM" time, and the ISO weekdays as "1,3,5", or NULL for every day. The zone and
  # the time go together; the code holds that, as SQLite cannot add a table CHECK to an old file.
  @schedule_rule [
    "timezone TEXT CHECK (length(CAST(timezone AS BLOB)) BETWEEN 1 AND 64)",
    "local_time TEXT CHECK (local_time GLOB '[0-2][0-9]:[0-5][0-9]')",
    "weekdays TEXT CHECK (weekdays GLOB '[1-7]*')"
  ]

  @records_owner_active_all """
  CREATE INDEX IF NOT EXISTS records_owner_active_all ON records (owner, active_at DESC, session_id ASC);
  """

  # Version 9: record the granting token id on schedules and subscriptions:
  # non-empty string = user token grant, "" = explicit server/API owner grant,
  # NULL = pre-v9 migrated row whose original token cannot be verified (refused
  # on unattended delivery until re-created).
  @grant_token """
  ALTER TABLE schedules ADD COLUMN token_id TEXT;
  ALTER TABLE subscriptions ADD COLUMN token_id TEXT;
  """

  # Version 10: make records.cwd nullable so sessions without a working directory
  # can be recorded without a dummy folder path. Runs with foreign_keys = OFF
  # outside the transaction so `labels` ON DELETE CASCADE is not triggered.
  @nullable_record_cwd """
  CREATE TABLE records_v10 (
    session_id TEXT PRIMARY KEY,
    owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
    title TEXT NOT NULL DEFAULT '',
    cwd TEXT,
    model TEXT NOT NULL,
    prompt TEXT NOT NULL DEFAULT '',
    active_at INTEGER NOT NULL,
    visibility TEXT NOT NULL DEFAULT 'private' CHECK (visibility IN ('private', 'hub')),
    archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL,
    parent_id TEXT,
    parent_kind TEXT CHECK (parent_kind IN ('child', 'thread')),
    pinned INTEGER NOT NULL DEFAULT 0 CHECK (pinned IN (0, 1)),
    snoozed_until INTEGER,
    settled_at INTEGER,
    archived_at INTEGER,
    last_read_seq INTEGER NOT NULL DEFAULT 0 CHECK (last_read_seq >= 0),
    CHECK ((parent_id IS NULL) = (parent_kind IS NULL))
  ) STRICT;

  INSERT INTO records_v10 (
    session_id, owner, project_id, title, cwd, model, prompt, active_at,
    visibility, archived, created_at, updated_at, parent_id, parent_kind,
    pinned, snoozed_until, settled_at, archived_at, last_read_seq
  )
  SELECT
    session_id, owner, project_id, title, cwd, model, prompt, active_at,
    visibility, archived, created_at, updated_at, parent_id, parent_kind,
    pinned, snoozed_until, settled_at, archived_at, last_read_seq
  FROM records;

  DROP TABLE records;
  ALTER TABLE records_v10 RENAME TO records;

  CREATE INDEX records_owner ON records (owner, updated_at);
  CREATE INDEX records_visibility ON records (visibility, updated_at);
  CREATE INDEX records_owner_active ON records (owner, cwd, active_at);
  CREATE INDEX records_visibility_active ON records (visibility, cwd, active_at);
  #{@records_owner_active_all}
  """

  @doc false
  def version, do: 10

  @doc "The SQL that rebuilds records with a nullable cwd column."
  @spec nullable_record_cwd_sql() :: String.t()
  def nullable_record_cwd_sql, do: @nullable_record_cwd

  @doc "The SQL that adds the granting token_id column to schedules and subscriptions."
  @spec grant_token_sql() :: String.t()
  def grant_token_sql, do: @grant_token

  @doc "The SQL that adds the owner active-time index to the records of an older file."
  @spec records_owner_active_all_sql() :: String.t()
  def records_owner_active_all_sql, do: @records_owner_active_all

  @doc "The SQL that adds the local wall-clock rule columns to the schedules of an older file."
  @spec schedule_rule_sql() :: String.t()
  def schedule_rule_sql,
    do: Enum.map_join(@schedule_rule, "\n", &"ALTER TABLE schedules ADD COLUMN #{&1};")

  @doc "The SQL that adds the icon column to the projects of an older file."
  @spec project_icon_sql() :: String.t()
  def project_icon_sql, do: "ALTER TABLE projects ADD COLUMN #{@project_icon};"

  @doc "The SQL that adds the inbox columns to the records of an older file."
  @spec inbox_sql() :: String.t()
  def inbox_sql, do: @inbox

  @doc "The SQL of the peers table, for a new file and for the upgrade."
  @spec peers_sql() :: String.t()
  def peers_sql, do: @peers

  @doc false
  def sql do
    """
    CREATE TABLE users (
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL UNIQUE,
      created_at INTEGER NOT NULL
    ) STRICT;

    CREATE TABLE tokens (
      id TEXT PRIMARY KEY,
      user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      name TEXT NOT NULL,
      key BLOB NOT NULL,
      created_at INTEGER NOT NULL
    ) STRICT;
    CREATE INDEX tokens_user ON tokens (user_id);

    CREATE TABLE projects (
      id TEXT PRIMARY KEY,
      owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      name TEXT NOT NULL,
      created_at INTEGER NOT NULL,
      #{@project_icon},
      UNIQUE (owner, name)
    ) STRICT;

    CREATE TABLE records (
      session_id TEXT PRIMARY KEY,
      owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
      title TEXT NOT NULL DEFAULT '',
      cwd TEXT,
      model TEXT NOT NULL,
      prompt TEXT NOT NULL DEFAULT '',
      active_at INTEGER NOT NULL,
      visibility TEXT NOT NULL DEFAULT 'private' CHECK (visibility IN ('private', 'hub')),
      archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
      created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL,
      parent_id TEXT,
      parent_kind TEXT CHECK (parent_kind IN ('child', 'thread')),
      pinned INTEGER NOT NULL DEFAULT 0 CHECK (pinned IN (0, 1)),
      snoozed_until INTEGER,
      settled_at INTEGER,
      archived_at INTEGER,
      last_read_seq INTEGER NOT NULL DEFAULT 0 CHECK (last_read_seq >= 0),
      CHECK ((parent_id IS NULL) = (parent_kind IS NULL))
    ) STRICT;
    CREATE INDEX records_owner ON records (owner, updated_at);
    CREATE INDEX records_visibility ON records (visibility, updated_at);
    CREATE INDEX records_owner_active ON records (owner, cwd, active_at);
    CREATE INDEX records_visibility_active ON records (visibility, cwd, active_at);
    #{@records_owner_active_all}

    CREATE TABLE labels (
      session_id TEXT NOT NULL REFERENCES records(session_id) ON DELETE CASCADE,
      label TEXT NOT NULL,
      PRIMARY KEY (session_id, label)
    ) STRICT;

    #{@subscriptions}

    #{@peers}

    CREATE TABLE schedules (
      id TEXT PRIMARY KEY,
      owner TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      session_id TEXT NOT NULL,
      prompt TEXT NOT NULL,
      at INTEGER NOT NULL,
      every INTEGER,
      run INTEGER NOT NULL DEFAULT 0,
      delivery_id TEXT,
      due_at INTEGER,
      next_try_at INTEGER,
      last_at INTEGER,
      last_outcome TEXT CHECK (last_outcome IN ('delivered', 'missed', 'refused', 'unconfirmed')),
      created_at INTEGER NOT NULL,
      subscription_id TEXT REFERENCES subscriptions(id) ON DELETE CASCADE,
      #{Enum.join(@schedule_rule, ",\n      ")},
      token_id TEXT
    ) STRICT;
    CREATE INDEX schedules_at ON schedules (at);
    CREATE INDEX schedules_next_try ON schedules (next_try_at);
    CREATE INDEX schedules_session ON schedules (session_id);
    CREATE INDEX schedules_subscription ON schedules (subscription_id);
    """
  end
end
