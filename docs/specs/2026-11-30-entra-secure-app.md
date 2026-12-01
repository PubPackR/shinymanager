# Every active dashboard runs without the old user file (T5)
Ticket: https://app.asana.com/0/0/1220826186035272/f (parent: https://app.asana.com/0/0/1220823360276345/f)

## Problem

Since T3 (spec `2026-11-27-entra-login.md`) dashboards built with `run_dashboard()` in
shiny-99-modules sign people in through Entra. Seven active apps do not use the template; they
wrap their own UI in `secure_app()`/`secure_server()` and still check passwords against
`base-data/database/shiny_users.sqlite`: shiny-17, 21, 24, 26, 29, 41 and shiny-99 `app.R`.
Everyone without an account still gets the old password window, so the file cannot go.

`check_credentials(path)` opens the SQLite as soon as it is evaluated
(`R/check_credentials.R:179`). shiny-41 stops at start when the file is missing (`app.R:81`),
shiny-99 `app.R:343` reads the role straight from it, and shiny-21 still has its SQLite tabs.

## Solution

The Entra login moves from the template into shinymanager's own `secure_app()` and
`secure_server()`, so any app that uses them signs in through Entra without code changes, once
the default is switched on (Q82).

- `secure_app(ui, ..., entra = getOption("shinymanager.entra", TRUE))` (FALSE until 1.0.529): for each request it resolves the identity as the template
  did (header on the server, gcloud account on a laptop, account with app access or a list
  member, view-as token). With an identity it renders `ui` plus the hidden one-time token input,
  the status line, the no-access bar and `shinymanager_where("application")`. Without one it
  shows the login fallback, or the rejection page once rejection is on.
- `secure_server(...)`: if the session carries the token it redeems it, writes the login log,
  refuses an impersonation that could not be logged, stores the identity in the session, starts
  "als Person ansehen" for list members and returns `reactiveValues` with `user`, `permission`,
  `email`, `mode`. The `check_credentials` argument is never evaluated in that case, so the
  SQLite is not touched. Without a token it runs the old password flow unchanged.
- Database: shinymanager opens one pool per process through Billomatics (`Suggests`,
  `requireNamespace`), with `entra_needed_tables()`. The template registers its own pool with
  `entra_set_pool()` so Entra sessions keep sharing one connection. If no pool can be opened the
  app falls back to the password window (or the rejection page).
- Page reloads for view-as use a small custom message handler, not shinyjs.
- The page carries `shinymanager_where("entra-pending")`; the server switches it to
  "application" only after the token is redeemed, so an expired login never starts an app
  without user. A session with token never falls back to another session's password login
  (`user_name()`, `key()`).
- An Entra session has no shinymanager admin panel, logout button or inactivity timeout.
- On `_test` instances the app name ends in `_test` and has no app access rows, so only list
  members get in there; checks for other people use "als Person ansehen".
- Rejection is an option, `shinymanager.entra_reject`. It was `FALSE` until the accounts were
  synced (01.12.2026) and is `TRUE` by default since 1.0.530; `FALSE` brings the password window
  back for one app. The template keeps Entra on when its pool cannot be opened while rejection is
  on, so such a process shows the rejection page instead of the password window.

The template (shiny-99-modules) drops its own `entra_*` functions and calls the package. shiny-21,
shiny-41 and shiny-99 `app.R` get one PR each for the parts that read the file directly.

## Decisions

- **Q67 Active apps:** the 7 apps with their own login (shiny-17, 21, 24, 26, 29, 41, shiny-99
  `app.R`) plus every `run_dashboard()` app. Archived or never deployed repos (02, 06, 09, 28,
  31, 36) and the `*_standalone.R` files stay out.
- **Q68 How the 7 apps move to Entra:** (c) the Entra logic goes into `secure_app()` and
  `secure_server()`; the apps need no code change.
- **Q76 Database connection for the account lookup:** (a) shinymanager opens its own pool through
  Billomatics (`Suggests`, `requireNamespace`); no app changes.
- **Q77 One implementation or two:** (a) the template's Entra functions move to shinymanager; the
  template calls `secure_app()`/`secure_server()`. The 7 apps get the status line and "als
  Person ansehen" too.
- **Q69 Rejection instead of fallback:** a page without password field, "Du hast keinen Zugriff
  auf dieses Dashboard. Wende dich an das Datenteam."; on a laptop without gcloud login a hint to
  run `gcloud auth login`. The shared accounts `admin` and `produkt` go away.
- **Q70 keys_database.sqlite:** T5 only moves the Shiny side: the password branch of
  `custom_access_keys(_2)` is not used in Entra sessions, `openrouter_public_key` comes from
  `studyflix-openrouter-api-key` after an `identical()` check like Q61. The keys tabs in shiny-21
  and deleting the file stay with the Secret Manager ticket. *The dependency of T5 on that
  ticket is dropped with Q81.*
- **Q78 Rollout order:** shinymanager PR with Entra in `secure_app()`/`secure_server()`, rejection
  off; pilot on shiny-29 `_test` (restart only); restart the other 6 apps plus the PRs for
  shiny-21, 41, 99 and the template; sync accounts; rejection as package default and restart all
  apps; delete the SQLite. *Order replaced by Q82.*
- **Q79 Story points and cut:** 5 SP, one subtask per PR, sync and deletion as closing subtasks.
- **Q73 Laptop copies:** a message in the data team's Teams channel with the delete command; each
  person confirms there.
- **Q74 Sync before going live:** the T2 scripts `export_shiny_credentials_sqlite.sql` and
  `check_shiny_accounts.sql` on a fresh copy in DBeaver; only what is missing in config is added;
  the fill ends with ROLLBACK until the result is right.
- **Q75 Admin app shiny-21:** only people on the admin list; the four SQLite tabs go (T4 Q35).
- **Q80 `openrouter_public_key` in Entra sessions:** "passt, Mapping raus": no mapping; it
  resolves to NULL like `postgresql_public_key`, because under `gsm` Billomatics reads the key
  from `studyflix-openrouter-api-key` itself and ignores the argument. The `identical()` check
  of Q70 is dropped.
- **Q82 Entra off by default until the rollout (replaces the "restart only" part of Q68 and the
  order of Q78):** (a) `entra` defaults to `getOption("shinymanager.entra", FALSE)`, because
  the package sits in the server's shared library and every app picks it up on its next process
  start, so the install alone would switch all 7 apps at once. Order: install (no effect);
  pilot shiny-29 `_test` from a branch with `options(shinymanager.entra = TRUE)`; deploy the
  template and the PRs for shiny-21 (which sets the option itself), 41 and 99; a shinymanager
  release switches the default on; check every app (validation 4); rejection as default; delete
  the file. Rollback of the default release: reinstall 1.0.528.
- **Q81 shiny-21 keys tabs under the admin gate:** (c) the gate is strict now: only Entra
  sessions of admin list members get in, a password session never does. The three
  keys_database tabs need the login password (`key()`, `encrypted_master_key`), so they are
  hidden and a "Secrets" tab says secrets live in Secret Manager. T5 therefore does not wait for
  the Secret Manager ticket; that ticket removes the hidden tabs and the file. New keys are not
  needed: on the server every app reads its service credentials from Secret Manager as
  `sa-shiny`, whatever the login, and the two real keys_database values the apps read are mapped
  since T3 (Q61, Q62).
- **Q83 Local database password in Entra sessions:** (a) on a laptop there is no typed password
  for `postgres_connect(local_pw = key())`, so Billomatics asked for the local PostgreSQL
  password on every connection. Billomatics keeps the password that connected in memory for the
  R session and asks once per session, as the old login did. Not chosen: reading `pgpass.conf`
  or `PGPASSWORD`, because the local database holds copies of production data and its password
  should not sit in a plain-text file (Billomatics 0.0.0.9188).
- **Q85 Lifetime of the local database password (replaces Q83):** (a) kept for one app run only.
  Q83 cached it in `Billomatics::postgres_connect()` for the whole R session, which also held it
  in every analysis or one-off that never started an app; that is reverted (Billomatics
  0.0.0.9189). Instead `entra_local_db_password()` asks once per app run on a laptop and an
  app-level `shiny::onStop()` callback drops it; `key()` returns it in Entra sessions, so every
  `postgres_connect(local_pw = key())` keeps working, and shinymanager's and the template's login
  pools use it too. On the server it is NULL (shinymanager 1.0.532). Outside apps
  `postgres_connect()` asks on every connection, as before.
- **Q84 secretsR version:** (b) shinymanager has no `Remotes` pin on secretsR any more and only
  imports `secretsR (>= 0.2.0)`; Billomatics, installed before shinymanager, decides the version.
  The Shiny image keeps secretsR 0.2.0 through Billomatics `c18421da`; laptops get 0.3.0 through
  Billomatics `main`. Before, installing shinymanager after Billomatics `main` could downgrade
  secretsR to 0.2.0, and Billomatics then failed to load (shinymanager 1.0.531).

## Affected

- shinymanager: `R/secure-app.R`, new `R/entra_app.R`, `NAMESPACE`, `DESCRIPTION` (Billomatics
  in Suggests), tests.
- shiny-99-modules: `func/app-templates/dashboard_template.R`, `app.R`.
- shiny-41-crm_company_matching `app.R`; shiny-21-Database_Management `app.R`.
- Read: `config.shiny_accounts`, `config.shiny_app_access`, `config.shiny_user_roles`,
  `raw.personio_persons`; written: `config.shiny_login_log`, `config.shiny_impersonation_log`.

## Out of scope

- The keys_database tabs in shiny-21 and deleting `keys_database.sqlite` (Secret Manager ticket).
- Archived and never deployed apps, the `*_standalone.R` files in shiny-99.
- Creating accounts on joining (T4 Q31).

## Validation

1. shiny-29 `_test` after install and restart: opens without password window, status line
   bottom right; `config.shiny_login_log` has the entry.
2. As a list member on shiny-29 `_test`: "als Person ansehen" works and is logged.
3. A template app (e.g. shiny-25 `_test`) behaves as before the template change.
4. Right after the default release, before rejection is switched on: each of the 7 apps
   (shiny-17, 21, 24, 26, 29, 41, shiny-99 `app.R`) shows its data with Entra login, also
   "als Person ansehen" for a sales person with permission level 0 (Q81, Q82). Until then a
   password login stays possible everywhere except shiny-21.
5. With `options(shinymanager.entra_reject = TRUE)` on a `_test` app: a person without account
   sees the rejection page, no password field.
6. After the deletion: every active app still opens.
