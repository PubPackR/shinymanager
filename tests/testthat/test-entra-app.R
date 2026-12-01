context("test-entra-app")

# Entra login inside secure_app() / secure_server() (spec 2026-11-30).

lists <- list(admin = "admin@studyflix.de",
              product = c("admin@studyflix.de", "product@studyflix.de"))

accounts <- data.frame(
  email = c("a@studyflix.de", "b@studyflix.de", "c@studyflix.de"),
  full_name = c("Anna A", "Ben B", "Cem C"),
  role_name = c("Teamlead", "Mitarbeiter", "Mitarbeiter"),
  has_app_access = c(TRUE, FALSE, NA),
  stringsAsFactors = FALSE
)



# ----- Pool -------------------------------------------------------------------

test_that("a pool that cannot be opened is not retried for five minutes", {
  entra_set_pool(NULL)
  on.exit(entra_set_pool(NULL), add = TRUE)
  counter <- new.env()
  counter$calls <- 0
  failing <- function() { counter$calls <- counter$calls + 1; stop("no database") }
  expect_message(expect_null(entra_pool(open = failing)), "no database")
  expect_null(entra_pool(open = failing))
  expect_equal(counter$calls, 1)

  entra_set_pool("registered")
  expect_equal(entra_pool(open = failing), "registered")
})


# ----- secure_app() part ------------------------------------------------------

page <- shiny::tags$div("app page")

test_that("without e-mail the request is turned away, or falls back when rejection is off", {
  old <- options(shinymanager.entra_reject = NULL)
  on.exit(options(old), add = TRUE)
  req <- list(QUERY_STRING = "")
  html <- as.character(entra_secure_request(req, page, pool = "pool", is_local = FALSE))
  expect_match(html, "keinen Zugriff auf dieses Dashboard", fixed = TRUE)
  expect_false(grepl("password", html, ignore.case = TRUE))
  expect_false(grepl("app page", html, fixed = TRUE))

  options(shinymanager.entra_reject = FALSE)
  expect_null(entra_secure_request(req, page, pool = "pool", is_local = FALSE))
})

test_that("rejection is on by default (Q69)", {
  old <- options(shinymanager.entra_reject = NULL)
  on.exit(options(old), add = TRUE)
  expect_true(entra_reject_enabled())
  options(shinymanager.entra_reject = FALSE)
  expect_false(entra_reject_enabled())
})

test_that("without a pool nobody is signed in and the rejection page follows", {
  old <- options(shinymanager.entra_reject = NULL)
  on.exit(options(old), add = TRUE)
  req <- list(HTTP_X_FORWARDED_EMAIL = "a@studyflix.de", QUERY_STRING = "")
  html <- as.character(entra_secure_request(req, page, pool = NULL, is_local = FALSE))
  expect_match(html, "keinen Zugriff auf dieses Dashboard", fixed = TRUE)

  options(shinymanager.entra_reject = FALSE)
  expect_null(entra_secure_request(req, page, pool = NULL, is_local = FALSE))
})

test_that("an identity gets the app with token, status line and a pending where", {
  req <- list(HTTP_X_FORWARDED_EMAIL = "a@studyflix.de", QUERY_STRING = "")
  ui_fn <- function(request) shiny::tags$div("app page")
  resolve <- function(req, pool, app_name, email) {
    entra_identity(email, "Anna A", "Teamlead", "normal")
  }
  html <- as.character(entra_secure_request(req, ui_fn, pool = "pool", is_local = FALSE,
                                            resolve = resolve))
  expect_match(html, "app page", fixed = TRUE)
  expect_match(html, 'id="entra_login_token"', fixed = TRUE)
  expect_match(html, 'autocomplete="off"', fixed = TRUE)
  expect_match(html, "angemeldet als a@studyflix.de", fixed = TRUE)
  # "application" only once the server has redeemed the token.
  expect_match(html, 'value="entra-pending"', fixed = TRUE)
  expect_false(grepl('value="application"', html, fixed = TRUE))
  expect_false(grepl("als Person ansehen", html, fixed = TRUE))
})

test_that("the rejection page on a laptop explains the gcloud login", {
  html <- as.character(entra_rejection_ui(on_laptop = TRUE))
  expect_match(html, "gcloud auth login", fixed = TRUE)
})


# ----- secure_server() part ---------------------------------------------------

fake_session <- function(token = NULL) {
  s <- shiny::MockShinySession$new()
  if (!is.null(token)) s$setInputs(entra_login_token = token)
  s
}

test_that("a session without token is turned away, or a password session when rejection is off", {
  old <- options(shinymanager.entra_reject = NULL)
  on.exit(options(old), add = TRUE)
  s <- fake_session()
  rv <- entra_secure_session(s, pool = "pool")
  expect_true(shiny::is.reactivevalues(rv))
  expect_null(shiny::isolate(rv$user))

  options(shinymanager.entra_reject = FALSE)
  expect_null(entra_secure_session(s, pool = "pool"))
})

test_that("a token signs the session in and logs it", {
  id <- entra_identity("a@studyflix.de", "Anna A", "Teamlead", "normal")
  s <- fake_session(entra_issue_token(id))
  logged <- new.env()
  rv <- entra_secure_session(s, pool = "pool",
                             log = function(con, identity, app_name) logged$email <- identity$email)
  expect_equal(logged$email, "a@studyflix.de")
  expect_equal(shiny::isolate(rv$user), "Anna A")
  expect_equal(shiny::isolate(rv$permission), "Teamlead")
  expect_equal(entra_session_login(s)$email, "a@studyflix.de")
})

test_that("an impersonation that cannot be logged is not opened", {
  actor <- entra_identity("admin@studyflix.de", "produkt", "Entwickler", "product",
                          "Ada Admin", "admin")
  id <- entra_impersonate(actor, accounts[1, ])
  s <- fake_session(entra_issue_token(id))
  expect_message(rv <- entra_secure_session(s, pool = "pool",
                                            log = function(...) stop("db down")),
                 "db down")
  expect_null(shiny::isolate(rv$user))
  expect_null(entra_session_login(s))
})

test_that("an expired token never borrows another session's password login", {
  old_user <- .entra_state$legacy_user_name
  old_key <- .entra_state$legacy_key
  on.exit({
    .entra_state$legacy_user_name <- old_user
    .entra_state$legacy_key <- old_key
  }, add = TRUE)
  .entra_state$legacy_user_name <- function() "Other Person"
  .entra_state$legacy_key <- function() "other password"

  s <- fake_session("no-such-token")
  rv <- entra_secure_session(s, pool = "pool")
  expect_null(shiny::isolate(rv$user))
  shiny::withReactiveDomain(s, {
    expect_null(user_name())
    expect_null(key())
  })
})


# ----- secure_app() / secure_server() -----------------------------------------

test_that("secure_server returns for an Entra session without evaluating check_credentials", {
  id <- entra_identity("a@studyflix.de", "Anna A", "Teamlead", "normal")
  s <- fake_session(entra_issue_token(id))
  entra_set_pool("pool")
  on.exit(entra_set_pool(NULL), add = TRUE)
  old <- options(shinymanager.application = "test-app")
  on.exit(options(old), add = TRUE)
  rv <- secure_server(check_credentials = stop("check_credentials was evaluated"),
                      session = s, entra = TRUE)
  expect_equal(shiny::isolate(rv$user), "Anna A")
})

test_that("Entra is on by default and the option can switch it off (Q82)", {
  old <- options(shinymanager.entra = NULL)
  on.exit(options(old), add = TRUE)
  expect_true(isTRUE(formals(secure_app)$entra |> eval()))
  expect_true(isTRUE(formals(secure_server)$entra |> eval()))
  options(shinymanager.entra = FALSE)
  expect_false(isTRUE(formals(secure_server)$entra |> eval()))

  req <- list(QUERY_STRING = "")
  # Without Entra the old login page is served, also when rejection is on.
  options(shinymanager.entra = FALSE, shinymanager.entra_reject = TRUE)
  html <- as.character(secure_app(page)(req))
  expect_false(grepl("keinen Zugriff auf dieses Dashboard", html, fixed = TRUE))
})


# ----- "als Person ansehen" ---------------------------------------------------

test_that("people are grouped by app access, unknown counts as without", {
  ch <- entra_view_as_choices(accounts)
  expect_named(ch, c("Mit Freigabe für dieses Dashboard", "Ohne Freigabe"))
  expect_equal(unlist(ch[[1]]), c("Anna A (Teamlead)" = "a@studyflix.de"))
  expect_equal(unlist(ch[[2]]), c("Ben B (Mitarbeiter)" = "b@studyflix.de",
                                  "Cem C (Mitarbeiter)" = "c@studyflix.de"))
})

test_that("a group with one person stays a group, an empty one is left out", {
  html <- as.character(shiny::selectizeInput("x", "Person",
                                             choices = entra_view_as_choices(accounts)))
  expect_match(html, '<optgroup label="Mit Freigabe', fixed = TRUE)
  expect_named(entra_view_as_choices(accounts[accounts$has_app_access %in% TRUE, ]),
               "Mit Freigabe für dieses Dashboard")
})


# ----- Keys -------------------------------------------------------------------

test_that("the OpenRouter token stays NULL in an Entra session (Q80)", {
  # Billomatics reads the OpenRouter key from Secret Manager under gsm and
  # ignores this argument, as for postgresql_public_key.
  expect_null(entra_access_key("openrouter_public_key", function(name) stop("not called")))
})
