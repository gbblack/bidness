# The Bidness data model

This document explains how Bidness models its data and, more importantly, why. It is written to be read top to bottom: each section starts from the simplest model that could work, shows where it breaks down for a book platform, and then introduces the abstraction that fixes it.

The source of truth is the initial migration, [001_create_initial_schemas.sql](api/data/migrations/001_create_initial_schemas.sql). If this document and the migration ever disagree, the migration wins and this document should be updated.

## At a glance

The diagram shows every table in the current migration, with row metadata (`created_at`, `last_modified`, `deleted_at`) omitted. Tables prefixed `private_` live in the `private` schema and tables prefixed `search_` in the `search` schema; all others are in `public`. Nothing links `public` and `private`; the `search` tables are derived from `public` (see [Search](#search)).

```mermaid
erDiagram
    contributors {
        bigint id PK
        uuid public_id UK
        varchar name
        text bio
    }

    works {
        bigint id PK
        uuid public_id UK
        bigint original_edition_id FK,UK "deferred, must be own edition"
    }

    editions {
        bigint id PK
        uuid public_id UK
        bigint work_id FK
        bigint based_on_edition_id FK "same work, nullable"
        varchar format FK
        varchar title
        varchar subtitle
        text description
        varchar language "BCP 47"
        varchar edition_label
        date published_on
    }

    edition_formats {
        varchar code PK
        varchar label
        varchar medium "print | digital | audio"
    }

    credit_roles {
        varchar code PK
        varchar label
    }

    credits {
        bigint id PK
        bigint edition_id FK
        bigint contributor_id FK
        varchar role FK
    }

    private_users {
        bigint id PK
        uuid public_id UK
        varchar email UK "one user per email"
        varchar display_name
    }

    private_credentials {
        bigint id PK
        bigint user_id FK,UK
        text password_hash
    }

    works ||--|| editions : "original edition"
    works ||--|{ editions : "has"
    editions |o--o{ editions : "based on"
    edition_formats ||--o{ editions : "format of"

    credit_roles ||--o{ credits : "role of"
    editions ||--o{ credits : "credited"
    contributors ||--o{ credits : "receives"

    private_users ||--o| private_credentials : "signs in with"

    search_editions {
        bigint edition_id PK,FK
        bigint work_id FK
        boolean is_original
        varchar title
        varchar language
        varchar format FK
        date published_on
    }

    search_authorships {
        bigint contributor_id PK,FK
        bigint work_id PK,FK
    }

    editions ||--o| search_editions : "projected as"
    contributors ||--o{ search_authorships : "authors"
    works ||--o{ search_authorships : "authored"
```

## Ground rules

A handful of conventions apply to every table. They are worth stating once, up front, because the rest of the model leans on them.

**The database owns structural integrity; the application owns value validation.** Relationships, uniqueness and cross-table rules (foreign keys, composite keys, partial unique indexes, the original-edition trigger) are enforced in the database. Field-level value checks (non-blank names, language tag shape, email format, password hash format, allowed media) are deliberately left out of the schema for now to keep it bare; the API validates them. They can be added back as `CHECK` constraints later without changing any table's shape.

**Every fact is stored exactly once.** The schema is kept in fourth normal form: if something can be derived from data that already exists, it is derived rather than stored. Duplicated facts eventually disagree, and when they do there is no way to tell which copy is right. Where a rule spans two tables, it is enforced with composite foreign keys rather than by copying a column across.

**Writes pay so reads don't have to.** Writes carry the cost of integrity and search: deferred foreign keys, triggers that keep the search projection current, and extra indexes. Reads stay cheap through targeted and covering indexes, a small set of views that do the joining once, and the search schema.

**Two identities per entity.** Every entity table has a `BIGINT` identity primary key (`id`) and a `UUID` public identifier (`public_id`, generated as UUIDv7). The `id` is internal. It is compact, fast to join on and used by every foreign key. The `public_id` is the only identifier that ever leaves the database, so URLs and API payloads never leak row counts or insertion order, and internal keys can change without breaking clients. UUIDv7 is time-ordered, so the public identifier indexes well too. Pure join tables have only an `id`, because nothing outside the database ever refers to an individual link.

**Row metadata is not the data model.** `created_at`, `last_modified` and `deleted_at` describe the row, not the thing it represents, and are ignored when reasoning about normal form.

**Nothing is hard-deleted by default.** Rows carry `created_at`, `last_modified` and a nullable `deleted_at`. Deleting means setting `deleted_at`. A shared trigger keeps `last_modified` current on every update, and the only `CHECK` constraints left stop timestamps going backwards (a row cannot be modified or deleted before it was created). Uniqueness rules use partial indexes that only consider active rows, so a soft-deleted record never blocks a new one. Soft-deleted rows are also removed from search, and restoring them (clearing `deleted_at`) puts them back. The one exception is credentials, which have no history worth keeping and are removed outright.

**The migration is idempotent.** It runs on every start-up, so every statement is written to be safe to repeat (`IF NOT EXISTS`, `CREATE OR REPLACE`, guarded `DO` blocks, `ON CONFLICT DO NOTHING`). The flip side is that `IF NOT EXISTS` only checks names. It will not reshape a table that already exists, so a structural change to the initial migration requires a fresh local database.

## Public and private

Data is split across three Postgres schemas: `public` and `private` hold the source data, and `search` holds a derived projection of `public` for fast search, described [later](#search).

The `public` schema holds the catalogue and the contributors credited in it: works, editions, contributors and credits. Everything here is safe to show to anyone.

The `private` schema holds people and everything tied to them: users and their credentials. This is personal data.

The split is a structural guarantee rather than a naming convention. Public tables never hold a foreign key into the private schema. Today nothing links the two at all; if a link is ever needed (for example, letting a user manage a contributor), it must point from private to public. A read-only role for the public API can be granted the `public` schema alone, and it then becomes impossible for a public query to leak personal data by accident. It also gives a clean answer to erasure requests: removing a user touches only private data, and the catalogue stays intact.

## The catalogue: works and editions

The obvious starting point is a `books` table with a title and a description. That works until the first translation, audiobook or reissue appears. A French translation is the same book in one sense (same authors, same story) but a different thing in another (different title, language, publisher and ISBN). Forcing both into one row means either duplicating the work and its authors, or losing the edition-specific detail.

So the catalogue separates the **work** from its **editions**.

A row in `works` is the abstract book. It holds almost nothing of its own: its row metadata and a required pointer to its original edition.

A row in `editions` is one concrete publication of a work: title and subtitle as published, description, language, format, edition label and publication date. Every edition belongs to exactly one work, through a required foreign key. Translations, audiobooks, reissues and revised editions are all just editions; what kind each one is, is derived rather than flagged.

Reading follows the same shape: the work page shows the work (`work_details`, taken from its original edition), then lists its editions (`edition_details`), filtered by language, format or medium using one covering index on `(work_id, language, format)`.

### The original edition is just an edition

The first publication of a work is not special data. It is an edition like any other, and the work points at it through `works.original_edition_id`. This is why `works` has no title column: a work's title, original language and first publication date *are* those of its original edition.

This creates a deliberate circle, made safe by two rules.

The work-to-edition foreign key is **deferred** to the end of the transaction, so the work and its original edition are inserted together. The usual pattern is to reserve the edition's id from its sequence, insert the work pointing at it, then insert the edition with that id (`OVERRIDING SYSTEM VALUE`). Both land in one transaction and the foreign key is checked at commit.

The foreign key is **composite** on `(edition id, work id)`, so a work's original edition must be one of *its own* editions, and an edition is the original of at most one work.

A deferred constraint trigger adds the one rule a foreign key cannot express: the original edition cannot be based on another edition, because it is the first.

### Derived editions

`based_on_edition_id` records the edition this one was produced from: the source of a translation, the text an audiobook narrates, the edition a revision updates. It uses the same composite foreign key technique, so the source must be an edition of the same work, and an edition can never be based on itself.

Whether an edition is the original, and whether it is a translation (its language differs from the original's), are computed in the read layer.

### Formats are data

Formats live in `edition_formats`, each grouped into a `medium` (`print`, `digital`, `audio`). A new product line is an `INSERT`, not a migration.

## Contributors: who can be credited

A naive `authors` table breaks down quickly. Books are translated, narrated, edited, copy-edited and illustrated as well as written; credits can belong to organisations; and publishers need to be credited too.

A **contributor** is anyone who can be credited: a name and a bio. It has no type. What a contributor did is a fact on a credit, so the same contributor can author one book, translate another and publish a third.

Contributors are catalogue data, not accounts. They are not linked to users.

## Credits

A credit links a contributor to an **edition** with a role. There is one credit table, `credits`, and every credit is made on an edition.

**Work credits are derived, not stored.** A work has no credits of its own. Its authors (and any other work-level contributors) are the contributors credited on its original edition, read through `credit_details` with `on_original`. This keeps every fact in one place: the original edition is where authorship is recorded, and translations, audiobooks and reissues carry only what is specific to them (translator, narrator, publisher). A derived edition does not need to repeat its authors; they are known from the work.

**Publishing is a credit.** Any contributor can publish, an edition can have several publishers, and an imprint is just another contributor. That covers self-publishing individuals and co-publishing.

**Roles are data.** `credit_roles` lists the roles; a new role is an `INSERT`. A contributor holds a given role on an edition at most once.

## Users: the private side

The private side is deliberately small: **one email, one user, one credential.**

### Users: one per email

A user is a person, identified by their email address. The `users` table holds the email and a display name, and nothing else. An email belongs to at most one active user.

### Credentials: one per user

Credentials live in a separate `credentials` table holding a password hash, with a required, unique foreign key to the user. Sign-in is by email, so there is no separate username.

Keeping credentials out of `users` means a user can exist before they can sign in, keeps the table authentication reads narrow, and leaves room for other sign-in methods (passkeys, OAuth) later. Only a password hash is ever stored; hashing is the API's job.

## The read layer

Strict normalisation means some common questions require joins. Rather than denormalising to avoid them, the joins are written once in views and backed by indexes. The views are plain views rather than materialised ones, so they are always consistent with the underlying data and there is no refresh step to forget.

`work_details` presents a work the way most callers think of it: with the title, subtitle, description, language and date of its original edition.

`edition_details` presents an edition with its work, its source edition, its format's medium, and the derived flags `is_original` and `is_translation`.

`credit_details` lists every active credit tagged with its work and with `on_original`, so "everything this contributor did", "who wrote this work" and "everyone involved in this work" are each a single read.

Indexing follows three rules. Every foreign key into an entity table has an index, so joins and referential checks are cheap; foreign keys into the small lookup tables (formats, roles) are not indexed, since their codes are never deleted. Uniqueness rules are partial unique indexes over active rows, and they double as lookups on their leading column. The common reverse lookups, such as an edition's credits or a contributor's credits, have covering indexes so they can be answered from the index alone.

Postgres only lets `CREATE OR REPLACE VIEW` add columns at the end of a view. Reshaping a view means dropping and recreating it.

## What the database does not enforce

Some rules are deliberately left out, either because they cannot be expressed without breaking the normal form or because they belong to the application.

- **Derived-edition consistency is partly the application's job.** The database ensures a source belongs to the same work and that the original edition has no source, but not, for example, that a translation's language differs from its source.
- **Every edition having a publisher is not enforced.** Publishing is a credit, and "at least one" across two tables is left to the application.
- **Which roles belong on which editions is the application's job.** The database does not stop, say, an `author` credit being added to a translation; by convention authors are credited on the original edition only.
- **Field values are not validated in the schema.** Blank names, malformed language tags or emails, and unknown media are rejected by the API, not by `CHECK` constraints.
- **Authorisation is not modelled as constraints.** Whether a user may edit the catalogue is a permission check, made in the API (or later with row-level security), not something a foreign key can express.

## Search

Search reads from a separate `search` schema rather than the catalogue tables. It is a derived projection, like an index: the application never writes to it. Triggers on works, editions, credits and contributors recompute the affected work's search rows in the same transaction, so an entry is searchable the moment it commits, and `search.rebuild()` can regenerate it all from the base tables.

- `search.editions` has one row per searchable edition (work, whether it is the original, title, language, format, date).
- `search.authorships` has one row per author of a searchable work.

Each is in BCNF: anything that depends on something else (a format's medium, a contributor's name, a work's original language) is joined, not copied. Every filter column has an index ending in `work_id`, so a broad filter such as "all French editions" is a single index-only scan.

**Soft deletes.** Only active rows are projected. Soft deleting an edition, work, author credit or contributor removes the matching search rows, and restoring it puts them back. Deleting a work's original edition hides the whole work, since the work takes its title from that edition.

**Fuzzy matching.** Titles and names are lower-cased and accent-folded, then matched two ways, both backed by trigram GIN indexes:

- substring: `Mocking` matches *To Kill a Mockingbird* and *Mockingjay*;
- fuzzy word match (`%>`): `Mokingjay` still finds *Mockingjay*.

Results are ranked as exact, then prefix, then substring, plus trigram word similarity.

**Broad filters.** Search filters run in the database, not the client, so "all French translations of English works" covers the whole catalogue rather than one page. Filters on an edition (language, format, medium, date) and on its work (original language, whether it is a translation, author) combine freely, and works and authors are both found through edition criteria. Each search returns a fixed page of 1000 rows plus the total match count; a facets query returns counts per filter value for the filter dropdowns.

**Normal form.** `search.editions` repeats edition columns, which is a controlled exception to "every fact stored once": like an index, it is never written directly, is kept in step by triggers in the same transaction, and can always be rebuilt. The source of truth remains the catalogue tables.

## Query files: shaped by the frontend

The schema is shaped by how data is stored; the query files in [api/data/queries](api/data/queries) are shaped by how the frontend reads it. Each file belongs to one page and holds everything that page needs, so building a page means reading one file, and the tables behind it can change without the frontend noticing. Queries only ever expose `public_id`s, never internal ids.

| File | Page | Queries |
|---|---|---|
| `author_page.sql` | `/authors/{public_id}` | `GetAuthor` (name, bio, work count), `ListAuthorWorks` |
| `work_page.sql` | `/works/{public_id}` | `GetWorkPage` (header from the original edition, authors, edition summary), `ListWorkAuthors`, `ListWorkEditions` (links to each edition page) |
| `edition_page.sql` | `/editions/{public_id}` | `GetEdition`, `ListEditionCredits` (translator, narrator, publisher, ...) |
| `search_page.sql` | Search list views | `SearchWorks`, `SearchEditions`, `SearchAuthors`, `SearchFacets` |
| `catalogue_writes.sql` | None (writes) | Soft delete and restore for works and editions |

Conventions:

- **One file per page.** A new page gets a new file. A query shared by two pages lives with the page it was written for, and the other page's file header points at it (the edition page reuses `ListWorkAuthors`).
- **Pages read the views; search reads the search schema.** Page queries join through `work_details`, `edition_details` and `credit_details`. Search queries read `search.editions` and `search.authorships`, joining back to the catalogue only for the 1000 rows on the page.
- **Return what the page shows.** Queries return display-ready rows: derived flags (`is_original`, `is_translation`), readable labels (role labels, media) and nested lists as JSON (a work's authors) rather than leaving the frontend to assemble them.
- **Writes are kept apart.** Writes are not page reads, so they live in their own files named for the domain, not the page.

## Seed data

Development data lives in [api/data/seed](api/data/seed) and mirrors the public/private split.

- `works.json` holds the public side: 50 works, each with its editions nested inside and each edition with its credits. One edition per work is marked `original`; others point at their source edition with `based_on`. Each credit nests its contributor, so a contributor credited many times appears in full each time with the same `public_id`, and is inserted once. Authors are credited on the original edition only.
- `users.json` holds 50 users; most carry a `password_hash` (bcrypt of `password`) and some have none, to cover users who cannot sign in yet.

[seed.go](api/data/seed.go) loads both files in a single transaction when the database has no works. Edition ids are reserved from the sequence first, so each work can point at its original edition before the editions are inserted, as described in [The original edition is just an edition](#the-original-edition-is-just-an-edition). The search triggers populate the search schema as rows are inserted. Every reference in the files is by `public_id`. If one points at something that does not exist, the seed fails with the name of the step rather than silently dropping rows.

## Changing the model

While the project is young, the model lives in the single initial migration and local databases are recreated whenever it changes. Once there is data worth keeping, changes should go in new, numbered migration files instead. At that point, record which migrations have been applied (a `schema_migrations` table), so that one-off data migrations such as backfills run exactly once rather than on every start-up.
