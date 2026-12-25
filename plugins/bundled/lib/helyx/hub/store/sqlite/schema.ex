defmodule Helyx.Hub.Store.SQLite.Schema do
  @moduledoc false

  @doc false
  def version, do: 2

  @doc false
  def sql do
    """
    CREATE TABLE IF NOT EXISTS _helyx_meta (
      component TEXT PRIMARY KEY,
      version INTEGER NOT NULL
    ) STRICT;

    CREATE TABLE users (
      id TEXT PRIMARY KEY,
      name TEXT NOT NULL UNIQUE,
      created_at INTEGER NOT NULL,
      is_default INTEGER NOT NULL DEFAULT 0 CHECK (is_default IN (0, 1))
    ) STRICT;
    CREATE UNIQUE INDEX users_default ON users (is_default) WHERE is_default = 1;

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
      icon TEXT CHECK (length(CAST(icon AS BLOB)) BETWEEN 1 AND 64),
      UNIQUE (owner, name)
    ) STRICT;

    CREATE TABLE records (
      session_id TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE,
      owner TEXT NOT NULL REFERENCES users(id),
      project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
      title TEXT NOT NULL DEFAULT '',
      visibility TEXT NOT NULL DEFAULT 'private' CHECK (visibility IN ('private', 'hub')),
      archived INTEGER NOT NULL DEFAULT 0 CHECK (archived IN (0, 1)),
      updated_at INTEGER NOT NULL,
      thread_of TEXT,
      pinned INTEGER NOT NULL DEFAULT 0 CHECK (pinned IN (0, 1)),
      snoozed_until INTEGER,
      settled_at INTEGER,
      archived_at INTEGER,
      last_read_seq INTEGER NOT NULL DEFAULT 0 CHECK (last_read_seq >= 0)
    ) STRICT;
    CREATE INDEX records_owner ON records (owner, updated_at DESC, session_id ASC);
    CREATE INDEX records_visibility ON records (visibility, updated_at DESC, session_id ASC);

    CREATE TABLE labels (
      session_id TEXT NOT NULL REFERENCES records(session_id) ON DELETE CASCADE,
      label TEXT NOT NULL,
      PRIMARY KEY (session_id, label)
    ) STRICT;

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
      token_id TEXT NOT NULL
    ) STRICT;
    CREATE INDEX subscriptions_owner ON subscriptions (owner);
    CREATE INDEX subscriptions_session ON subscriptions (session_id);

    CREATE TABLE peers (
      name TEXT NOT NULL,
      kind TEXT NOT NULL CHECK (kind IN ('hands', 'client')),
      public_key BLOB NOT NULL,
      created_at INTEGER NOT NULL,
      PRIMARY KEY (kind, name)
    ) STRICT;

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
      timezone TEXT CHECK (length(CAST(timezone AS BLOB)) BETWEEN 1 AND 64),
      local_time TEXT CHECK (local_time GLOB '[0-2][0-9]:[0-5][0-9]'),
      weekdays TEXT CHECK (weekdays GLOB '[1-7]*'),
      token_id TEXT NOT NULL,
      CHECK ((timezone IS NULL) = (local_time IS NULL))
    ) STRICT;
    CREATE INDEX schedules_at ON schedules (at);
    CREATE INDEX schedules_next_try ON schedules (next_try_at);
    CREATE INDEX schedules_session ON schedules (session_id);
    CREATE INDEX schedules_subscription ON schedules (subscription_id);

    INSERT INTO _helyx_meta (component, version) VALUES ('hub', #{version()});
    """
  end

  @doc false
  def session_trigger_sql do
    """
    CREATE TRIGGER IF NOT EXISTS records_after_session_insert
    AFTER INSERT ON sessions
    BEGIN
      INSERT OR IGNORE INTO records (session_id, owner, updated_at)
      SELECT NEW.id, u.id, NEW.created_at
      FROM users u
      WHERE u.is_default = 1;
    END;
    """
  end
end
