# The Bidness data model

This document explains how Bidness models its data and, more importantly, why. It is written to be read top to bottom: each section starts from the simplest model that could work, shows where it breaks down for a book platform, and then introduces the abstraction that fixes it.

The source of truth is the initial migration, [001_create_initial_schemas.sql](api/data/migrations/001_create_initial_schemas.sql). If this document and the migration ever disagree, the migration wins and this document should be updated.

## Ground rules

A handful of conventions apply to every table. They are worth stating once, up front, because the rest of the model leans on them.

**The database is responsible for integrity.** Any rule that can be expressed as a constraint is expressed as a constraint, not left to application code. If a row exists, it is valid. Application code can still validate early to give friendlier errors, but it is never the last line of defence.

**Every fact is stored exactly once.** The schema is kept in a strict normal form: if something can be derived from data that already exists, it is derived rather than stored. Duplicated facts eventually disagree, and when they do there is no way to tell which copy is right. Where a rule spans two tables, it is enforced with composite foreign keys rather than by copying a column across.

**Writes pay so reads don't have to.** Writes carry the cost of integrity: check constraints, deferred foreign keys, triggers and extra indexes. Reads stay cheap through targeted and covering indexes and a small set of views that do the joining once, in one place.

**Two identities per entity.** Every entity table has a `BIGINT` identity primary key (`id`) and a `UUID` public identifier (`public_id`, generated as UUIDv7). The `id` is internal. It is compact, fast to join on and used by every foreign key. The `public_id` is the only identifier that ever leaves the database, so URLs and API payloads never leak row counts or insertion order, and internal keys can change without breaking clients. UUIDv7 is time-ordered, so the public identifier indexes well too. Pure join tables have only an `id`, because nothing outside the database ever refers to an individual link.

**Nothing is hard-deleted by default.** Rows carry `created_at`, `last_modified` and a nullable `deleted_at`. Deleting means setting `deleted_at`. A shared trigger keeps `last_modified` current on every update, and check constraints stop timestamps going backwards (a row cannot be modified or deleted before it was created). Uniqueness rules use partial indexes that only consider active rows, so a soft-deleted record never blocks a new one. There are two exceptions, both cases where there is no history worth keeping: login credentials, and the entries on a list, which are removed outright.

**The migration is idempotent.** It runs on every start-up, so every statement is written to be safe to repeat (`IF NOT EXISTS`, `CREATE OR REPLACE`, guarded `DO` blocks, `ON CONFLICT DO NOTHING`). The flip side is that `IF NOT EXISTS` only checks names. It will not reshape a table that already exists, so a structural change to the initial migration requires a fresh local database.

## Public and private

Data is split across two Postgres schemas.

The `public` schema holds the catalogue and the public identities that appear in it: books, editions, profiles and credits. Everything here is safe to show to anyone.

The `private` schema holds people and everything tied to them: credentials, teams, team members and lists. This is personal data.

The split is a structural guarantee rather than a naming convention. Public tables never hold a foreign key into the private schema; links always point from private to public. A read-only role for the public API can be granted the `public` schema alone, and it then becomes impossible for a public query to leak personal data by accident. It also gives a clean answer to erasure requests: removing a person touches only private data, and the catalogue they contributed to stays intact.

## The catalogue: works and editions

The obvious starting point is a `books` table with a title and a description. That works until the first translation or reissue appears. A French translation is the same book in one sense, because it has the same authors and the same story, but in another sense it is a different thing entirely, with a different title, language, publisher and ISBN. Forcing both into one row means either duplicating the work (and its authors) or losing the edition-specific detail.

So the catalogue separates the **work** from its **publications**.

A row in `books` is the abstract work. It holds almost nothing of its own: its identifiers, its timestamps, and a pointer to its original edition.

A row in `editions` is one concrete publication of a work: its title as printed, description, language, format (hardcover, paperback, ebook or audiobook), edition label, publisher, publication date and ISBN-13. Every edition belongs to exactly one book.

### The original edition is just an edition

The first publication of a work is not special data. It is an edition like any other, and the book points at it through `books.original_edition_id`. This is why `books` has no title column. A book's title *is* the title of its original edition, and storing it twice would create a second copy that could drift.

This creates a deliberate circle: a book requires its original edition, and that edition requires its book. Two rules make the circle safe.

The first is that the book-to-edition foreign key is **deferred** to the end of the transaction, so the book and its original edition can be inserted together in any order. Because `editions.id` is generated by the database, the usual pattern is to reserve the edition's id from its sequence first, insert the book pointing at that id, then insert the edition with the reserved id. Both rows land in one transaction and the foreign key is checked at commit.

The second is that the foreign key is **composite**: it matches on both the edition's id and its book id. That means a book's original edition must be one of *its own* editions. You cannot point one book at another book's edition, and an edition can be the original of at most one book.

### Translations

A translation is an edition whose language differs from that of the original. Language is stored as a BCP 47 tag (`en`, `fr`, `pt-BR`) and validated by format.

Where a translation was made from a specific edition, `translated_from_edition_id` records the source. This uses the same composite foreign key technique, so a translation's source must be an edition of the same book, never another work. An edition also cannot be translated from itself.

Whether an edition is the original, and whether it is a translation, are both derivable (by comparing against the book's original edition), so neither is stored as a flag. They are computed in the read layer described below.

ISBN-13s are validated by format and checksum through an immutable function, and must be unique among active editions.

## Profiles: who can be credited

The next naive table is `authors`. It breaks down quickly. Books are not only written: they are translated, narrated, edited and illustrated. Credits can belong to an organisation as easily as to a person, such as a studio narrating an audiobook, an agency translating a novel or a collective writing under a shared name. And publishers need a public identity of their own.

Creating a table for each kind of contributor would multiply tables and make "everything this person worked on" a query across all of them. Instead, the model separates **who someone is** from **what they did**.

A **profile** is a public identity that can be credited or can publish. It has a `kind`, which is either `individual` or `organization`, plus a name, bio and website. That is all a profile knows about itself. Whether a profile is an author, a translator or a publisher is not a property of the profile. It is a fact about a particular credit, recorded where that credit lives. The same individual can write one book and translate another without any change to their profile.

Profiles exist independently of anyone using the platform. A historical author who will never sign up has a profile just as much as a living author who manages their own. As described later, a profile is also the account that users join, so an unclaimed profile is simply one with no members.

### Publishers must be organisations

An edition's publisher is a single profile, so it is a column on `editions` (`publisher_id`) rather than a credit. Unlike other credits, though, a publisher must be an organisation.

That rule is enforced without copying data. Profiles expose a unique key on `(id, kind)`. Editions have a generated column, `publisher_kind`, whose value is always the constant `'organization'`, and the foreign key matches `(publisher_id, publisher_kind)` against `(id, kind)`. An individual can therefore never be set as a publisher. Equally, an organisation that is in use as a publisher can never be changed to an individual, because the foreign key would no longer match. Nobody writes the constant column, so it can never be wrong.

## Credits

With identity and contribution separated, a credit is simply a link between a profile and something in the catalogue.

Credits come in two scopes, because some facts belong to the work and others to one publication of it.

**Credits on the work** live in `book_credits`, which links a profile to a book with a role. Authorship is the obvious example. It is a fact about the work, not about any one printing of it, so it is recorded once on the book rather than repeated on every edition. A French translation is still by the original author; that is known from the book. Any profile can be credited, so a collective writing under one name is an organisation credited as an author here, possibly alongside individual co-authors.

**Credits on a publication** live in `edition_credits`, which links a profile to an edition with a role such as translator, editor, illustrator or narrator. These are facts about one specific publication: the French translator had nothing to do with the English audiobook.

**Roles are data, not schema.** Both tables draw their roles from one `credit_roles` lookup table, and each role says whether it applies to a book or an edition. Each credit table has a constant generated column naming its own scope, which is included in its foreign key to `credit_roles`. That is the same technique used for publishers, and it means `author` can only ever be a book credit and `translator` only ever an edition credit. A role's scope cannot be changed while it is in use. Supporting a new kind of credit, such as an anthology editor credited on the work, is an `INSERT`, not a migration.

## People and access: the private side

The private side follows the user model Ka Wai Cheung describes in [Building the optimal user database model for your application](https://kawaicheung.io/essays/building-the-optimal-users-database-model.html), written about DoneDone, adapted for a book platform. That article evolves a model from a single `Users` table into Users, Logins, Memberships, Companies and Accounts. The same steps apply here for the same reasons, with two twists: the role of the account is played by the public profile itself, and access is granted to groups rather than to individual memberships. In this model the article's Companies are **teams** and its Memberships are **team members**.

### Users: personal information only

A user is a person using the platform. The `users` table holds personal information, a display name and an email address, and nothing else.

Notably, there is no user "type". It is tempting to mark users as readers, authors or publishers, but people are frequently several at once: an author reads, an editor writes, an author runs their own imprint. A type column cannot express that, and type-specific columns would sit empty on most rows. Instead, every user is a reader by default, and acting as anything else comes from being in one of a profile's teams, described below.

### Logins: credentials kept apart

Credentials live in a separate `logins` table holding a username and a password hash. It has a required foreign key to the user, made unique so that each user has at most one set of credentials.

Keeping credentials out of `users` means a user can exist before they can sign in. That happens in practice: a literary agent adds an author who has not registered yet to the author's own profile, or a publisher invites an editor. Without the split, those users would need nullable usernames and password hashes, and uniqueness on a nullable username becomes awkward. As the article notes, placing the foreign key on `logins` rather than on `users` is what lets the relationship be required instead of nullable. It also keeps the table that authentication reads constantly as narrow as possible.

Password hashes must look like a bcrypt or argon2id hash, so a plaintext password can never be stored by mistake.

### Profiles are the accounts

In the article, an account is the tenant that users join. Here that role is played by the **profile**. A publisher's profile is what its staff join; an author's profile is what the author, and their agent, join.

An earlier version of this model kept a separate private account behind each profile, linked by a join table. That layer turned out to be redundant. The account held nothing but a name the profile already had, the link allowed only one account per profile anyway, and the cases it was meant for, such as several pen names or an author running their own imprint, are expressed just as well by one user belonging to teams on several profiles. That is exactly what teams are for. Removing the extra layer leaves each fact in one place.

This is the article's argument about logins, applied to the public side. Just as a user can exist without a login, a profile can exist without members, and that is all an unclaimed profile is. There is no nullable owner column and no placeholder account. Claiming a profile simply means joining it.

Teams live in the private schema even though profiles are public, so references still run from private to public and the public side never learns who manages a profile. If account-level private data appears later, such as billing details or settings, it belongs in its own private table with a required, unique foreign key to the profile, the same way logins hang off users.

### Teams: groups within a profile

The article introduces Companies as groups of users within an account, with the notion of an "admin company" whose members alone may administer the account. Here they are **teams**, and they belong to a profile.

A publisher's profile might have an in-house staff team, an editorial team, a marketing team and a team for an external distribution partner. An author's profile has the author's own team and, if they are represented, a team for their literary agency. Team names are unique within a profile.

Access is a property of the team, not of each person in it. Every team has one access level:

- `manage`: everything, including the profile itself and its teams.
- `edit`: the profile's catalogue and credits.
- `view`: read-only access to private information about the profile.

Everyone in a team can do what the team can do. This generalises the article's admin company: the in-house staff team manages, editorial edits, and the distributor views. Putting access on the group rather than on each member means a person's access is never stored twice. It also means there is no combination to forbid, such as an admin sitting in a non-admin group, and a finer-grained level later is a single new value.

### Team members: how a user reaches a profile

A **team member** row connects a user to a team, and through it to the team's profile and that team's access. It carries only the details specific to that relationship rather than to the person, such as an optional contact email for that context. A user can manage their own author profile and each of their pen names, and sit in a publisher's editorial team, with a different work address in each.

A team member can be pending. Their `verified_at` stays empty until an invitation is accepted or a claim is confirmed, for example when a real author arrives to take over an existing catalogue entry.

Being in a team answers "what can this person do here?", which is access, and access is something people gain and lose. Facts about what someone *did* are not tied to it. Credits belong to profiles and lists belong to the user, so leaving a publisher removes access without rewriting history.

## Lists

Readers are users, so their reading data hangs directly off the user.

A **list** is a user's named, ordered collection of books, much like a playlist. Every user has one built-in list, `read_later`, which is where "mark for later" puts things. They can also create any number of `custom` lists, such as a book-club reading order or gift ideas. The database guarantees at most one active read-later list per user.

A **list entry** places a book on a list at a position. Entries point at the book rather than an edition, because people save "this book" rather than a particular printing. A book appears at most once per list, and positions are unique within a list. The position constraint is deferred to the end of the transaction, so entries can be reordered or swapped freely as long as the result is consistent when it commits. Reordering costs a few writes, but reading a list in order is a single indexed scan.

List entries are one of the two exceptions to soft deletion. Removing a book from a list leaves no history worth keeping, and hard deletes are what allow positions to be strictly unique.

## The read layer

Strict normalisation means some common questions require joins. Rather than denormalising to avoid them, the joins are written once in views and backed by indexes. The views are plain views rather than materialised ones, so they are always consistent with the underlying data and there is no refresh step to forget.

`book_details` presents a book the way most callers think of it: with the title, description and language of its original edition.

`edition_details` presents an edition with its book, its publisher's name, the edition it was translated from, and the two derived flags, `is_original` and `is_translation`.

`private.user_profiles` answers "which profiles can this user act as, and how?" by following user, team member, team and profile in one step, returning the team's access level. It returns only active rows at every level.

Indexing follows three rules. Every foreign key has an index, so joins and referential checks are cheap. Uniqueness rules are partial unique indexes over active rows, and they double as lookups on their leading column. The common reverse lookups, such as a book's authors, a profile's credits or a team's members, have covering indexes so they can be answered from the index alone.

Postgres only lets `CREATE OR REPLACE VIEW` add columns at the end of a view. Reshaping a view means dropping and recreating it.

## What the database does not enforce

Some rules are deliberately left out, either because they cannot be expressed without breaking the normal form or because they belong to the application.

- **A user may be in several teams within the same profile.** DoneDone limits a user to one company per account. Enforcing that here would mean copying the profile onto every team member row, which breaks the normal form, or adding a trigger. Belonging to two teams is also reasonable for a publisher's staff.
- **There is no single owner per profile.** Ownership is expressed as being in a team with `manage` access, and a profile may have more than one such team. "Exactly one owner", or even "at least one", spans two tables and is not enforced.
- **List positions do not have to be contiguous.** They are unique and positive, but gaps are allowed; the order is what matters.
- **Translation consistency is partly the application's job.** The database ensures a translation's source belongs to the same book, but not that its language differs from the source, nor that an original edition has no source of its own.
- **Authorisation is not modelled as constraints.** Whether a member may edit a profile or publish under it is a permission check, made in the API (or later with row-level security), not something a foreign key can express.

## Seed data

Development data lives in [api/data/seed](api/data/seed) and mirrors the public/private split.

- `profiles.json` holds the public side: every profile with its books nested inside, and each book with its editions. Nesting a book under a profile credits that profile as an author, so a co-authored book appears in full under each of its authors with the same `public_id`. Edition-level credits, such as translators and narrators, are listed on each edition.
- `users.json` holds each user with an optional login and their lists, each with its ordered entries.
- `teams.json` holds each team with the profile it belongs to and its members.

[seed.go](api/data/seed.go) loads all three in a single transaction when the database is empty. Every reference in the files is by `public_id`. If one points at something that does not exist, the seed fails with the name of the step rather than silently dropping rows.

## Changing the model

While the project is young, the model lives in the single initial migration and local databases are recreated whenever it changes. Once there is data worth keeping, changes should go in new, numbered migration files instead. At that point, record which migrations have been applied (a `schema_migrations` table), so that one-off data migrations such as backfills run exactly once rather than on every start-up.
