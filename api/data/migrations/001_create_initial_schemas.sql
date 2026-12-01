-- Normalised schema (4NF): every fact is stored once and enforced by the
-- database. Writes pay for integrity (constraints, deferred FK checks,
-- triggers); reads stay cheap through targeted indexes and the views at the
-- bottom of the file.
--
-- created_at, last_modified and deleted_at are row metadata, not part of the
-- data model, and are ignored when reasoning about normal form.
--
-- public  : the catalogue and the contributors credited in it, safe to expose.
-- private : users and everything tied to them (credentials). Private tables
--           point at public ones, never the reverse.

CREATE SCHEMA IF NOT EXISTS private;

-- Search support: trigram matching (substring and fuzzy) and accent folding
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS unaccent;

-- ---------------------------------------------------------------------------
-- Public catalogue
-- ---------------------------------------------------------------------------

-- Anyone who can be credited on an edition: an author,
-- translator, narrator, publisher. What they did is recorded on the credit,
-- not here, so the same contributor can author one book and translate another.
CREATE TABLE IF NOT EXISTS contributors (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id       UUID NOT NULL DEFAULT uuidv7() UNIQUE,

    name            VARCHAR(255) NOT NULL,
    bio             TEXT,

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- Formats as data, so a new product (e.g. serialised chapters, braille) is an
-- INSERT rather than a migration. The medium groups formats for filtering.
CREATE TABLE IF NOT EXISTS edition_formats (
    code            VARCHAR(20) PRIMARY KEY,
    label           VARCHAR(50) NOT NULL,
    medium          VARCHAR(10) NOT NULL
);

INSERT INTO edition_formats (code, label, medium) VALUES
    ('hardcover', 'Hardcover', 'print'),
    ('paperback', 'Paperback', 'print'),
    ('ebook', 'Ebook', 'digital'),
    ('audiobook', 'Audiobook', 'audio')
ON CONFLICT (code) DO NOTHING;

-- A work is the abstract book. It owns nothing descriptive of its own: its
-- title, language and first publication are those of its original edition.
CREATE TABLE IF NOT EXISTS works (
    id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id           UUID NOT NULL DEFAULT uuidv7() UNIQUE,

    original_edition_id BIGINT NOT NULL UNIQUE,

    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at          TIMESTAMPTZ,

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- One concrete publication of a work: the original, a translation, an
-- audiobook, a reissue. Whether it is any of those is derived (read layer),
-- never stored as a flag.
CREATE TABLE IF NOT EXISTS editions (
    id                  BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id           UUID NOT NULL DEFAULT uuidv7() UNIQUE,

    work_id             BIGINT NOT NULL REFERENCES works(id),
    -- The edition this one was produced from: the source of a translation,
    -- the text an audiobook narrates, the edition a revision updates
    based_on_edition_id BIGINT,
    format              VARCHAR(20) NOT NULL REFERENCES edition_formats(code),

    title               VARCHAR(500) NOT NULL,
    subtitle            VARCHAR(500),
    description         TEXT,
    language            VARCHAR(35) NOT NULL,
    edition_label       VARCHAR(100),
    published_on        DATE,

    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at          TIMESTAMPTZ,

    -- Target for composite FKs that pin an edition to a specific work
    UNIQUE (id, work_id),

    -- A source must be an edition of the same work, and never itself
    FOREIGN KEY (based_on_edition_id, work_id) REFERENCES editions (id, work_id),
    CHECK (based_on_edition_id <> id),

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- works <-> editions is circular, so the original edition FK is deferred to
-- commit. Being composite, it also guarantees the original edition belongs to
-- the same work. Wrapped in DO because ADD CONSTRAINT has no IF NOT EXISTS.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'works_original_edition_fk'
    ) THEN
        ALTER TABLE works
            ADD CONSTRAINT works_original_edition_fk
            FOREIGN KEY (original_edition_id, id) REFERENCES editions (id, work_id)
            DEFERRABLE INITIALLY DEFERRED;
    END IF;
END
$$;

-- Credit roles as data, so a new kind of credit is an INSERT rather than a
-- schema change. Publishing is a credit too, which lets an individual
-- self-publish and lets co-publishers or imprints be added later.
CREATE TABLE IF NOT EXISTS credit_roles (
    code            VARCHAR(20) PRIMARY KEY,
    label           VARCHAR(50) NOT NULL
);

INSERT INTO credit_roles (code, label) VALUES
    ('author', 'Author'),
    ('translator', 'Translator'),
    ('editor', 'Editor'),
    ('copy_editor', 'Copy editor'),
    ('illustrator', 'Illustrator'),
    ('cover_artist', 'Cover artist'),
    ('narrator', 'Narrator'),
    ('publisher', 'Publisher')
ON CONFLICT (code) DO NOTHING;

-- Every credit is made on an edition. A work's credits are derived from its
-- editions (see credit_details), so e.g. a work's authors are those
-- credited on its original edition.
CREATE TABLE IF NOT EXISTS credits (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    edition_id      BIGINT NOT NULL REFERENCES editions(id),
    contributor_id  BIGINT NOT NULL REFERENCES contributors(id),
    role            VARCHAR(20) NOT NULL REFERENCES credit_roles(code),

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- ---------------------------------------------------------------------------
-- Private user data
-- ---------------------------------------------------------------------------

-- The person behind one login, identified by their email: one email, one
-- user. Credentials live in their own table, so a user can exist before they
-- can sign in.
CREATE TABLE IF NOT EXISTS private.users (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_id       UUID NOT NULL DEFAULT uuidv7() UNIQUE,

    email           VARCHAR(320) NOT NULL,
    display_name    VARCHAR(100) NOT NULL,

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at      TIMESTAMPTZ,

    CHECK (last_modified >= created_at),
    CHECK (deleted_at IS NULL OR deleted_at >= created_at)
);

-- Credentials, kept thin and separate from personal information. Sign-in is
-- by the user's email; UNIQUE on user_id makes it one credential per user.
-- Removing credentials is a hard delete, so there is no deleted_at.
CREATE TABLE IF NOT EXISTS private.credentials (
    id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,

    user_id         BIGINT NOT NULL UNIQUE REFERENCES private.users(id),
    password_hash   TEXT NOT NULL,

    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_modified   TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CHECK (last_modified >= created_at)
);

-- ---------------------------------------------------------------------------
-- Indexes
-- ---------------------------------------------------------------------------

-- Hard FK indexes over all rows (referential checks see deleted rows too).
-- FKs into the small lookup tables (formats, roles) are not indexed;
-- their codes are never deleted.
CREATE INDEX IF NOT EXISTS idx_editions_based_on_edition_id
    ON editions (based_on_edition_id);

CREATE INDEX IF NOT EXISTS idx_editions_work_id
    ON editions (work_id);

CREATE INDEX IF NOT EXISTS idx_credits_edition_id
    ON credits (edition_id);

CREATE INDEX IF NOT EXISTS idx_credits_contributor_id
    ON credits (contributor_id);

-- Uniqueness over active rows
CREATE UNIQUE INDEX IF NOT EXISTS idx_credits_unique_active
    ON credits (edition_id, role, contributor_id)
    WHERE deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_users_email_unique_active
    ON private.users (email)
    WHERE deleted_at IS NULL;

-- Read paths: work -> editions filtered by language/format, contributor -> credits
CREATE INDEX IF NOT EXISTS idx_editions_work_active
    ON editions (work_id, language, format)
    INCLUDE (published_on)
    WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_credits_contributor_active
    ON credits (contributor_id, role, edition_id)
    WHERE deleted_at IS NULL;

-- ---------------------------------------------------------------------------
-- Triggers
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION update_last_modified()
RETURNS TRIGGER AS $$
BEGIN
    NEW.last_modified = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER contributors_last_modified
BEFORE UPDATE ON contributors
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER works_last_modified
BEFORE UPDATE ON works
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER editions_last_modified
BEFORE UPDATE ON editions
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER credits_last_modified
BEFORE UPDATE ON credits
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER users_last_modified
BEFORE UPDATE ON private.users
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

CREATE OR REPLACE TRIGGER credentials_last_modified
BEFORE UPDATE ON private.credentials
FOR EACH ROW
EXECUTE FUNCTION update_last_modified();

-- An original edition is the first publication: it cannot be based on
-- another edition. Spans two tables, so it is a deferred constraint trigger
-- checked at commit, after the work and its original edition both exist.
CREATE OR REPLACE FUNCTION check_original_edition_has_no_source()
RETURNS TRIGGER AS $$
DECLARE
    target_work_id BIGINT;
BEGIN
    IF TG_TABLE_NAME = 'works' THEN
        target_work_id := NEW.id;
    ELSE
        target_work_id := NEW.work_id;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM works w
        INNER JOIN editions e
            ON e.id = w.original_edition_id
        WHERE e.based_on_edition_id IS NOT NULL
          AND w.id = target_work_id
    ) THEN
        RAISE EXCEPTION 'an original edition cannot be based on another edition'
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- Constraint triggers cannot be replaced, so they are guarded like the FK above
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger WHERE tgname = 'works_original_edition_has_no_source'
    ) THEN
        CREATE CONSTRAINT TRIGGER works_original_edition_has_no_source
        AFTER INSERT OR UPDATE OF original_edition_id ON works
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW
        EXECUTE FUNCTION check_original_edition_has_no_source();
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger WHERE tgname = 'editions_original_edition_has_no_source'
    ) THEN
        CREATE CONSTRAINT TRIGGER editions_original_edition_has_no_source
        AFTER INSERT OR UPDATE OF based_on_edition_id, work_id ON editions
        DEFERRABLE INITIALLY DEFERRED
        FOR EACH ROW
        EXECUTE FUNCTION check_original_edition_has_no_source();
    END IF;
END
$$;

-- ---------------------------------------------------------------------------
-- Read layer
-- ---------------------------------------------------------------------------

-- Derived facts (a work's title, whether an edition is the original, a
-- translation or an audiobook) are computed here rather than stored.
-- CREATE OR REPLACE VIEW can only append columns; drop the view to reshape it.
CREATE OR REPLACE VIEW work_details AS
SELECT
    w.id,
    w.public_id,
    oe.public_id    AS original_edition_public_id,
    oe.title,
    oe.subtitle,
    oe.description,
    oe.language     AS original_language,
    oe.published_on AS first_published_on,
    w.created_at,
    w.last_modified,
    w.deleted_at
FROM works w
INNER JOIN editions oe
    ON oe.id = w.original_edition_id;

CREATE OR REPLACE VIEW edition_details AS
SELECT
    e.id,
    e.public_id,
    e.work_id,
    w.public_id                     AS work_public_id,
    src.public_id                   AS based_on_public_id,
    e.title,
    e.subtitle,
    e.description,
    e.language,
    e.format,
    f.medium,
    e.edition_label,
    e.published_on,
    (e.id = w.original_edition_id)  AS is_original,
    (e.language <> oe.language)     AS is_translation,
    e.created_at,
    e.last_modified,
    e.deleted_at
FROM editions e
INNER JOIN works w
    ON w.id = e.work_id
INNER JOIN editions oe
    ON oe.id = w.original_edition_id
INNER JOIN edition_formats f
    ON f.code = e.format
LEFT JOIN editions src
    ON src.id = e.based_on_edition_id;

-- Every active credit, tagged with its work and whether it was made on the
-- work's original edition. A work's own credits (its authors) are those on
-- its original edition, so they are derived rather than stored twice.
CREATE OR REPLACE VIEW credit_details AS
SELECT
    e.work_id,
    c.edition_id,
    (c.edition_id = w.original_edition_id)  AS on_original,
    c.contributor_id,
    c.role
FROM credits c
INNER JOIN editions e
    ON e.id = c.edition_id
INNER JOIN works w
    ON w.id = e.work_id
WHERE c.deleted_at IS NULL
  AND e.deleted_at IS NULL;

-- ---------------------------------------------------------------------------
-- Search
-- ---------------------------------------------------------------------------

-- The search schema is a derived projection of the catalogue, like an index:
-- it is never written by the application, only by the triggers below, in the
-- same transaction as the change that caused it. A new or edited entry is
-- searchable the moment it commits, and the whole schema can be rebuilt from
-- the base tables at any time (search.rebuild()).
--
-- It holds only what is searchable: active editions of active works whose
-- original edition is active, and active authors of those works. Soft
-- deleting a row removes it from search; restoring it puts it back.
--
-- Each table is in BCNF on its own (every column depends only on the key).
-- Facts that depend on something else, such as a format's medium or a work's
-- original language, are joined rather than copied.
CREATE SCHEMA IF NOT EXISTS search;

-- Lower-cased and accent-folded, so 'Émile' matches 'emile'. unaccent() is
-- only STABLE, so this wrapper pins its dictionary to be usable in indexes.
CREATE OR REPLACE FUNCTION search.normalise(value TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE STRICT PARALLEL SAFE
AS $$
    SELECT lower(public.unaccent('public.unaccent'::regdictionary, value));
$$;

-- A LIKE pattern matching the term anywhere, with wildcards in the term escaped
CREATE OR REPLACE FUNCTION search.contains_pattern(term TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE STRICT PARALLEL SAFE
AS $$
    SELECT '%' || replace(replace(replace(term, '\', '\\'), '%', '\%'), '_', '\_') || '%';
$$;

-- One row per searchable edition, carrying the columns editions are filtered on
CREATE TABLE IF NOT EXISTS search.editions (
    edition_id      BIGINT PRIMARY KEY REFERENCES editions(id) ON DELETE CASCADE,
    work_id         BIGINT NOT NULL REFERENCES works(id) ON DELETE CASCADE,
    is_original     BOOLEAN NOT NULL,
    title           VARCHAR(500) NOT NULL,
    language        VARCHAR(35) NOT NULL,
    format          VARCHAR(20) NOT NULL REFERENCES edition_formats(code),
    published_on    DATE
);

-- Who wrote each searchable work: an active author credit on its original
-- edition, by an active contributor
CREATE TABLE IF NOT EXISTS search.authorships (
    contributor_id  BIGINT NOT NULL REFERENCES contributors(id) ON DELETE CASCADE,
    work_id         BIGINT NOT NULL REFERENCES works(id) ON DELETE CASCADE,

    PRIMARY KEY (contributor_id, work_id)
);

-- A work's original edition: its title, original language and first date
CREATE UNIQUE INDEX IF NOT EXISTS idx_search_editions_original
    ON search.editions (work_id)
    INCLUDE (title, language, published_on)
    WHERE is_original;

-- Every filter leads with its column and ends in work_id, so a broad filter
-- such as "all French editions" is a single index-only scan
CREATE INDEX IF NOT EXISTS idx_search_editions_work
    ON search.editions (work_id, language, format, published_on);

CREATE INDEX IF NOT EXISTS idx_search_editions_language
    ON search.editions (language, work_id);

CREATE INDEX IF NOT EXISTS idx_search_editions_format
    ON search.editions (format, work_id);

CREATE INDEX IF NOT EXISTS idx_search_editions_published_on
    ON search.editions (published_on, work_id);

-- Substring (LIKE '%term%') and fuzzy (<%) title matching
CREATE INDEX IF NOT EXISTS idx_search_editions_title_trgm
    ON search.editions USING GIN (search.normalise(title) gin_trgm_ops);

CREATE INDEX IF NOT EXISTS idx_search_authorships_work
    ON search.authorships (work_id, contributor_id);

-- Author names are matched on the base table: a name depends only on the
-- contributor, so copying it into search would add nothing but a second copy
CREATE INDEX IF NOT EXISTS idx_contributors_name_trgm
    ON contributors USING GIN (search.normalise(name) gin_trgm_ops)
    WHERE deleted_at IS NULL;

-- Recompute every search row for one work from the base tables. Called by the
-- triggers below; covers inserts, edits, soft deletes and restores alike.
CREATE OR REPLACE FUNCTION search.refresh_work(target_work_id BIGINT)
RETURNS VOID
LANGUAGE sql
AS $$
    DELETE FROM search.authorships WHERE work_id = target_work_id;
    DELETE FROM search.editions WHERE work_id = target_work_id;

    INSERT INTO search.editions (
        edition_id, work_id, is_original, title, language, format, published_on
    )
    SELECT
        e.id,
        e.work_id,
        e.id = w.original_edition_id,
        e.title,
        e.language,
        e.format,
        e.published_on
    FROM works w
    INNER JOIN editions oe
        ON oe.id = w.original_edition_id
       AND oe.deleted_at IS NULL
    INNER JOIN editions e
        ON e.work_id = w.id
       AND e.deleted_at IS NULL
    WHERE w.id = target_work_id
      AND w.deleted_at IS NULL;

    INSERT INTO search.authorships (contributor_id, work_id)
    SELECT DISTINCT c.contributor_id, se.work_id
    FROM search.editions se
    INNER JOIN credits c
        ON c.edition_id = se.edition_id
       AND c.role = 'author'
       AND c.deleted_at IS NULL
    INNER JOIN contributors ct
        ON ct.id = c.contributor_id
       AND ct.deleted_at IS NULL
    WHERE se.work_id = target_work_id
      AND se.is_original;
$$;

CREATE OR REPLACE FUNCTION search.rebuild()
RETURNS VOID
LANGUAGE sql
AS $$
    TRUNCATE search.authorships, search.editions;
    SELECT search.refresh_work(id) FROM works;
$$;

CREATE OR REPLACE FUNCTION search.on_work_change()
RETURNS TRIGGER AS $$
BEGIN
    PERFORM search.refresh_work(NEW.id);
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION search.on_edition_change()
RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP <> 'INSERT' THEN
        PERFORM search.refresh_work(OLD.work_id);
    END IF;
    IF TG_OP = 'INSERT' OR (TG_OP = 'UPDATE' AND NEW.work_id <> OLD.work_id) THEN
        PERFORM search.refresh_work(NEW.work_id);
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION search.on_credit_change()
RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP <> 'INSERT' AND OLD.role = 'author' THEN
        PERFORM search.refresh_work(e.work_id) FROM editions e WHERE e.id = OLD.edition_id;
    END IF;
    IF TG_OP <> 'DELETE' AND NEW.role = 'author' THEN
        PERFORM search.refresh_work(e.work_id) FROM editions e WHERE e.id = NEW.edition_id;
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION search.on_contributor_change()
RETURNS TRIGGER AS $$
BEGIN
    PERFORM search.refresh_work(work_id)
    FROM (
        SELECT DISTINCT e.work_id
        FROM credits c
        INNER JOIN editions e
            ON e.id = c.edition_id
        WHERE c.contributor_id = NEW.id
          AND c.role = 'author'
    ) affected;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- Only columns that search depends on fire a refresh
CREATE OR REPLACE TRIGGER works_search
AFTER INSERT OR UPDATE OF original_edition_id, deleted_at ON works
FOR EACH ROW
EXECUTE FUNCTION search.on_work_change();

CREATE OR REPLACE TRIGGER editions_search
AFTER INSERT OR DELETE OR UPDATE OF work_id, title, language, format, published_on, deleted_at ON editions
FOR EACH ROW
EXECUTE FUNCTION search.on_edition_change();

CREATE OR REPLACE TRIGGER credits_search
AFTER INSERT OR DELETE OR UPDATE OF edition_id, contributor_id, role, deleted_at ON credits
FOR EACH ROW
EXECUTE FUNCTION search.on_credit_change();

CREATE OR REPLACE TRIGGER contributors_search
AFTER UPDATE OF deleted_at ON contributors
FOR EACH ROW
EXECUTE FUNCTION search.on_contributor_change();

-- Populate search once for a database that predates it
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM search.editions) AND EXISTS (SELECT 1 FROM editions) THEN
        PERFORM search.rebuild();
    END IF;
END
$$;
