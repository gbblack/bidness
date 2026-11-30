-- Normalised schema: every fact is stored once and enforced by the database.
-- Writes pay for integrity (constraints, deferred FK checks, triggers); reads
-- stay cheap through targeted indexes and the views at the bottom of the file.
--
-- public  : the catalogue and the profiles credited in it, safe to expose.
-- private : users and everything tied to them (credentials, team access,
--           lists). Private tables point at public ones, never the reverse.

CREATE SCHEMA IF NOT EXISTS private;

CREATE OR REPLACE FUNCTION is_valid_isbn13(isbn TEXT)
RETURNS BOOLEAN
LANGUAGE sql
IMMUTABLE STRICT
AS $$
    SELECT CASE
        WHEN isbn ~ '^97[89][0-9]{10}$' THEN (
            SELECT SUM(substr(isbn, i, 1)::INT * CASE WHEN i % 2 = 0 THEN 3 ELSE 1 END)
            FROM generate_series(1, 13) AS i
        ) % 10 = 0
        ELSE FALSE
    END;
$$;

-- ---------------------------------------------------------------------------
-- Public catalogue
-- ---------------------------------------------------------------------------

-- The account at the centre of the model (DoneDone's "account"): the public
-- identity that is credited or publishes, and that users join through teams.
-- An individual (author, translator, narrator, ...) or an organisation
-- (publisher, studio, collective, ...). What a profile did is recorded on the
-- credit, not here. A profile with no members is simply unclaimed, e.g. a
-- historical author, just as a user can exist without a login.
CREATE TABLE IF NOT EXISTS profiles (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id       UUID NOT NULL DEFAULT uuidv7() UNIQUE,

    kind            VARCHAR(20) NOT NULL CHECK (kind IN ('individual', 'organization')),
    name            VARCHAR(255) NOT NULL CHECK (btrim(name) <> ''),
    bio             TEXT,
    website         VARCHAR(2048) CHECK (website ~ '^https?://[^[:space:]]+$'),

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    -- Target for FKs that only accept one kind of profile
    UNIQUE (id, kind),

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- A book is the abstract work. Everything about a specific publication,
-- including its title and its original publication, lives on editions.
CREATE TABLE IF NOT EXISTS books (
    id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id           UUID NOT NULL DEFAULT uuidv7() UNIQUE,

    original_edition_id BIGINT NOT NULL UNIQUE,

    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at          TIMESTAMPTZ,

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

CREATE TABLE IF NOT EXISTS editions (
    id                          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id                   UUID NOT NULL DEFAULT uuidv7() UNIQUE,

    book_id                     BIGINT NOT NULL REFERENCES books(id),
    translated_from_edition_id  BIGINT,
    publisher_id                BIGINT,
    -- Constant, so the FK below can require the publisher to be an organisation
    publisher_kind              VARCHAR(20) GENERATED ALWAYS AS ('organization') STORED,

    title                       VARCHAR(500) NOT NULL CHECK (btrim(title) <> ''),
    description                 TEXT,
    -- BCP 47 language tag, e.g. 'en', 'pt-BR'
    language                    VARCHAR(35) NOT NULL
                                CHECK (language ~ '^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$'),
    format                      VARCHAR(20)
                                CHECK (format IN ('hardcover', 'paperback', 'ebook', 'audiobook')),
    edition_label               VARCHAR(100),
    published_on                DATE,
    isbn_13                     CHAR(13) CHECK (is_valid_isbn13(isbn_13)),

    created_at                  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified               TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at                  TIMESTAMPTZ,

    -- Target for composite FKs that pin an edition to a specific book
    UNIQUE (id, book_id),

    -- A translation's source must be an edition of the same book
    FOREIGN KEY (translated_from_edition_id, book_id) REFERENCES editions (id, book_id),
    CHECK (translated_from_edition_id <> id),

    FOREIGN KEY (publisher_id, publisher_kind) REFERENCES profiles (id, kind),

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- books <-> editions is circular, so the original edition FK is deferred to
-- commit. Being composite, it also guarantees the original edition belongs to
-- the same book. Wrapped in DO because ADD CONSTRAINT has no IF NOT EXISTS.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'books_original_edition_fk'
    ) THEN
        ALTER TABLE books
            ADD CONSTRAINT books_original_edition_fk
            FOREIGN KEY (original_edition_id, id) REFERENCES editions (id, book_id)
            DEFERRABLE INITIALLY DEFERRED;
    END IF;
END
$$;

-- Credit roles as data, so a new kind of credit is an INSERT rather than a
-- schema change. Each role applies either to the work (book) or to a specific
-- publication (edition), and the credit tables below only accept roles of
-- their own scope.
CREATE TABLE IF NOT EXISTS credit_roles (
    code            VARCHAR(20) PRIMARY KEY CHECK (code ~ '^[a-z][a-z_]*$'),
    label           VARCHAR(50) NOT NULL CHECK (btrim(label) <> ''),
    applies_to      VARCHAR(10) NOT NULL CHECK (applies_to IN ('book', 'edition')),

    -- Target for the scoped FKs on book_credits and edition_credits
    UNIQUE (code, applies_to)
);

INSERT INTO credit_roles (code, label, applies_to) VALUES
    ('author', 'Author', 'book'),
    ('translator', 'Translator', 'edition'),
    ('editor', 'Editor', 'edition'),
    ('illustrator', 'Illustrator', 'edition'),
    ('narrator', 'Narrator', 'edition')
ON CONFLICT (code) DO NOTHING;

-- Credits on the work, e.g. its authors. Any profile can be credited (an
-- individual, or an organisation such as a collective).
CREATE TABLE IF NOT EXISTS book_credits (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    book_id         BIGINT NOT NULL REFERENCES books(id),
    profile_id      BIGINT NOT NULL REFERENCES profiles(id),
    role            VARCHAR(20) NOT NULL,
    -- Constant, so the FK below only accepts book-scoped roles
    role_applies_to VARCHAR(10) GENERATED ALWAYS AS ('book') STORED,

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    FOREIGN KEY (role, role_applies_to) REFERENCES credit_roles (code, applies_to),

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- Credits on one specific publication, e.g. its translator or narrator
CREATE TABLE IF NOT EXISTS edition_credits (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    edition_id      BIGINT NOT NULL REFERENCES editions(id),
    profile_id      BIGINT NOT NULL REFERENCES profiles(id),
    role            VARCHAR(20) NOT NULL,
    -- Constant, so the FK below only accepts edition-scoped roles
    role_applies_to VARCHAR(10) GENERATED ALWAYS AS ('edition') STORED,

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    FOREIGN KEY (role, role_applies_to) REFERENCES credit_roles (code, applies_to),

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- ---------------------------------------------------------------------------
-- Private user data
-- ---------------------------------------------------------------------------

-- A person using the platform: personal information only. There is
-- deliberately no user "type": every user can read, and acting as an author or
-- publisher comes from being in one of that profile's teams. Credentials live on
-- logins, so a user can exist before they can sign in (e.g. an author invited
-- by their publisher).
CREATE TABLE IF NOT EXISTS private.users (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id       UUID NOT NULL DEFAULT uuidv7() UNIQUE,

    email           VARCHAR(320) NOT NULL
                    CHECK (email = lower(btrim(email)) AND email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
    display_name    VARCHAR(100) NOT NULL CHECK (btrim(display_name) <> ''),

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- Credentials, kept thin and separate from personal information. The FK lives
-- here (not on users) so it can be required, and UNIQUE makes it one-to-one.
-- Removing credentials is a hard delete, so there is no deleted_at.
CREATE TABLE IF NOT EXISTS private.logins (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    user_id         BIGINT NOT NULL UNIQUE REFERENCES private.users(id),
    username        VARCHAR(30) NOT NULL UNIQUE CHECK (username ~ '^[a-z0-9][a-z0-9_.]{2,29}$'),
    password_hash   TEXT NOT NULL
                    CHECK (password_hash ~ '^\$(2[aby]\$[0-9]{2}\$[./A-Za-z0-9]{53}|argon2id\$.+)$'),

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CHECK (last_modified >= created_at)
);

-- Groups of users within a profile (DoneDone's "companies"), e.g. a
-- publisher's in-house staff, an editorial team, an external distributor, or an
-- author's literary agency. Access is granted to the team, not to individual
-- members: everyone in a team can do what the team can do.
--   manage : everything, including the profile itself and its teams
--   edit   : the profile's catalogue and credits
--   view   : read-only access to private information about the profile
CREATE TABLE IF NOT EXISTS private.teams (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id       UUID NOT NULL DEFAULT uuidv7() UNIQUE,

    profile_id      BIGINT NOT NULL REFERENCES profiles(id),
    name            VARCHAR(255) NOT NULL CHECK (btrim(name) <> ''),
    access          VARCHAR(10) NOT NULL CHECK (access IN ('manage', 'edit', 'view')),

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- A user's place in a team, and through it their access to the team's
-- profile. Details specific to that relationship (work contact email) live
-- here rather than on users. One user can be in teams on many profiles: their
-- own author profile, each pen name, their imprint, the publisher they work for.
CREATE TABLE IF NOT EXISTS private.team_members (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    team_id         BIGINT NOT NULL REFERENCES private.teams(id),
    user_id         BIGINT NOT NULL REFERENCES private.users(id),
    contact_email   VARCHAR(320)
                    CHECK (contact_email = lower(btrim(contact_email)) AND contact_email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
    -- NULL while pending: an invitation not yet accepted, or a claim on an
    -- existing profile not yet verified
    verified_at     TIMESTAMPTZ,

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    CHECK (verified_at IS NULL OR verified_at >= created_at),
    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- A user's lists of books: the built-in "read later" list that every "mark for
-- later" action adds to, and any number of custom, playlist-style lists.
-- Lists belong to the user, not a team, so they survive leaving a team.
CREATE TABLE IF NOT EXISTS private.lists (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id       UUID NOT NULL DEFAULT uuidv7() UNIQUE,

    user_id         BIGINT NOT NULL REFERENCES private.users(id),
    kind            VARCHAR(20) NOT NULL CHECK (kind IN ('read_later', 'custom')),
    name            VARCHAR(100) NOT NULL CHECK (btrim(name) <> ''),
    description     TEXT,

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- The books on a list, in order. Entries point at the work rather than an
-- edition, as people save "this book" rather than a particular printing.
-- Removing an entry is a hard delete (there is no history worth keeping), which
-- lets positions be unique per list and swapped freely within a transaction.
CREATE TABLE IF NOT EXISTS private.list_entries (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    list_id         BIGINT NOT NULL REFERENCES private.lists(id),
    book_id         BIGINT NOT NULL REFERENCES books(id),
    position        INTEGER NOT NULL CHECK (position > 0),

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    UNIQUE (list_id, book_id),
    -- Deferred so entries can be reordered without temporary collisions
    UNIQUE (list_id, position) DEFERRABLE INITIALLY DEFERRED,

    CHECK (last_modified >= created_at)
);

-- ---------------------------------------------------------------------------
-- Indexes
-- ---------------------------------------------------------------------------

-- Foreign key lookup indexes
CREATE INDEX IF NOT EXISTS idx_editions_book_id
    ON editions (book_id);

CREATE INDEX IF NOT EXISTS idx_editions_translated_from_edition_id
    ON editions (translated_from_edition_id);

CREATE INDEX IF NOT EXISTS idx_editions_publisher_id
    ON editions (publisher_id);

CREATE INDEX IF NOT EXISTS idx_book_credits_book_id
    ON book_credits (book_id);

CREATE INDEX IF NOT EXISTS idx_book_credits_profile_id
    ON book_credits (profile_id);

CREATE INDEX IF NOT EXISTS idx_book_credits_role
    ON book_credits (role);

CREATE INDEX IF NOT EXISTS idx_edition_credits_edition_id
    ON edition_credits (edition_id);

CREATE INDEX IF NOT EXISTS idx_edition_credits_profile_id
    ON edition_credits (profile_id);

CREATE INDEX IF NOT EXISTS idx_edition_credits_role
    ON edition_credits (role);

CREATE INDEX IF NOT EXISTS idx_teams_profile_id
    ON private.teams (profile_id);

CREATE INDEX IF NOT EXISTS idx_team_members_team_id
    ON private.team_members (team_id);

CREATE INDEX IF NOT EXISTS idx_team_members_user_id
    ON private.team_members (user_id);

CREATE INDEX IF NOT EXISTS idx_lists_user_id
    ON private.lists (user_id);

CREATE INDEX IF NOT EXISTS idx_list_entries_book_id
    ON private.list_entries (book_id);

-- Prevent duplicate active rows. These also serve lookups on their leading
-- column.
CREATE UNIQUE INDEX IF NOT EXISTS idx_book_credits_unique_active
    ON book_credits (book_id, profile_id, role)
    WHERE deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_edition_credits_unique_active
    ON edition_credits (edition_id, profile_id, role)
    WHERE deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_editions_isbn_13_unique_active
    ON editions (isbn_13)
    WHERE isbn_13 IS NOT NULL AND deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_users_email_unique_active
    ON private.users (email)
    WHERE deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_teams_profile_name_unique_active
    ON private.teams (profile_id, name)
    WHERE deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_team_members_unique_active
    ON private.team_members (team_id, user_id)
    WHERE deleted_at IS NULL;

-- Every user has at most one "read later" list
CREATE UNIQUE INDEX IF NOT EXISTS idx_lists_one_read_later_active
    ON private.lists (user_id)
    WHERE kind = 'read_later' AND deleted_at IS NULL;

-- Covering indexes for the reverse lookups
CREATE INDEX IF NOT EXISTS idx_book_credits_profile_active
    ON book_credits (profile_id, book_id)
    WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_editions_book_active
    ON editions (book_id, language)
    WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_editions_publisher_active
    ON editions (publisher_id, book_id)
    WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_edition_credits_profile_active
    ON edition_credits (profile_id, edition_id)
    WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_teams_profile_active
    ON private.teams (profile_id, id)
    WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_team_members_user_active
    ON private.team_members (user_id, team_id)
    WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_lists_user_active
    ON private.lists (user_id, id)
    WHERE deleted_at IS NULL;

-- ---------------------------------------------------------------------------
-- Triggers
-- ---------------------------------------------------------------------------

-- Automatically update last_modified field
CREATE OR REPLACE FUNCTION update_last_modified()
RETURNS TRIGGER AS $$
BEGIN
    NEW.last_modified = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER profiles_last_modified
BEFORE UPDATE ON profiles
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER books_last_modified
BEFORE UPDATE ON books
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER editions_last_modified
BEFORE UPDATE ON editions
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER book_credits_last_modified
BEFORE UPDATE ON book_credits
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER edition_credits_last_modified
BEFORE UPDATE ON edition_credits
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER users_last_modified
BEFORE UPDATE ON private.users
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER logins_last_modified
BEFORE UPDATE ON private.logins
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER teams_last_modified
BEFORE UPDATE ON private.teams
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER team_members_last_modified
BEFORE UPDATE ON private.team_members
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER lists_last_modified
BEFORE UPDATE ON private.lists
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER list_entries_last_modified
BEFORE UPDATE ON private.list_entries
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

-- ---------------------------------------------------------------------------
-- Read layer
-- ---------------------------------------------------------------------------

-- Derived facts (a book's title, whether an edition is the original or a
-- translation) are computed here rather than stored.
-- CREATE OR REPLACE VIEW can only append columns; drop the view to reshape it.
CREATE OR REPLACE VIEW book_details AS
SELECT
    b.id,
    b.public_id,
    oe.public_id    AS original_edition_public_id,
    oe.title,
    oe.description,
    oe.language     AS original_language,
    b.created_at,
    b.last_modified,
    b.deleted_at
FROM books b
INNER JOIN editions oe
    ON oe.id = b.original_edition_id;

CREATE OR REPLACE VIEW edition_details AS
SELECT
    e.id,
    e.public_id,
    b.public_id                     AS book_public_id,
    src.public_id                   AS translated_from_public_id,
    pub.public_id                   AS publisher_public_id,
    pub.name                        AS publisher_name,
    e.title,
    e.description,
    e.language,
    e.format,
    e.edition_label,
    e.published_on,
    e.isbn_13,
    (e.id = b.original_edition_id)  AS is_original,
    (e.language <> oe.language)     AS is_translation,
    e.created_at,
    e.last_modified,
    e.deleted_at
FROM editions e
INNER JOIN books b
    ON b.id = e.book_id
INNER JOIN editions oe
    ON oe.id = b.original_edition_id
LEFT JOIN editions src
    ON src.id = e.translated_from_edition_id
LEFT JOIN profiles pub
    ON pub.id = e.publisher_id;

-- Which public profiles each user can act as, and with what access:
-- user -> team member -> team -> profile. Only active rows are included.
CREATE OR REPLACE VIEW private.user_profiles AS
SELECT
    u.id            AS user_id,
    u.public_id     AS user_public_id,
    t.public_id     AS team_public_id,
    t.name          AS team_name,
    t.access,
    tm.verified_at,
    p.id            AS profile_id,
    p.public_id     AS profile_public_id,
    p.kind          AS profile_kind,
    p.name          AS profile_name
FROM private.team_members tm
INNER JOIN private.users u
    ON u.id = tm.user_id
INNER JOIN private.teams t
    ON t.id = tm.team_id
INNER JOIN profiles p
    ON p.id = t.profile_id
WHERE tm.deleted_at IS NULL
  AND u.deleted_at IS NULL
  AND t.deleted_at IS NULL
  AND p.deleted_at IS NULL;
