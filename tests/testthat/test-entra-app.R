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
  calls <- 0
  failing <- function() { calls <<- calls + 1; stop("no database") }
  expect_message(expect_null(entra_pool(open = failing)), "no database")
  expect_null(entra_pool(open = failing))
  expect_equal(calls, 1)

  entra_set_pool("registered")
  expect_equal(entra_pool(open = failing), "registered")
})


# ----- secure_app() part ------------------------------------------------------

page <- shiny::tags$div("app page")

test_that("without e-mail the request falls back, or is turned away once rejection is on", {
  req <- list(QUERY_STRING = "")
  expect_null(entra_secure_request(req, page, pool = "pool", is_local = FALSE))

  old <- options(shinymanager.entra_reject = TRUE)
  on.exit(options(old), add = TRUE)
  html <- as.character(entra_secure_request(req, page, pool = "pool", is_local = FALSE))
  expect_match(html, "keinen Zugriff auf dieses Dashboard", fixed = TRUE)
  expect_false(grepl("password", html, ignore.case = TRUE))
  expect_false(grepl("app page", html, fixed = TRUE))
})

test_that("without a pool nobody is signed in", {
  req <- list(HTTP_X_FORWARDED_EMAIL = "a@studyflix.de", QUERY_STRING = "")
  expect_null(entra_secure_request(req, page, pool = NULL, is_local = FALSE))
})

test_that("an identity gets the app with token, status line and where = application", {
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
  expect_match(html, 'value="application"', fixed = TRUE)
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

test_that("a session without token is a password session, or turned away", {
  s <- fake_session()
  expect_null(entra_secure_session(s, pool = "pool"))

  old <- options(shinymanager.entra_reject = TRUE)
  on.exit(options(old), add = TRUE)
  rv <- entra_secure_session(s, pool = "pool")
  expect_true(shiny::is.reactivevalues(rv))
  expect_null(shiny::isolate(rv$user))
})

test_that("a token signs the session in and logs it", {
  id <- entra_identity("a@studyflix.de", "Anna A", "Teamlead", "normal")
  s <- fake_session(entra_issue_token(id))
  logged <- NULL
  rv <- entra_secure_session(s, pool = "pool",
                             log = function(con, identity, app_name) logged <<- identity$email)
  expect_equal(logged, "a@studyflix.de")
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
