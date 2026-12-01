# Entra login inside secure_app() / secure_server()
#
# Moved here from the dashboard template of shiny-99-modules (spec
# docs/specs/2026-11-30-entra-secure-app.md, Q68 and Q77), so every app that
# wraps its UI in secure_app() signs people in through Entra after a package
# install and a restart, without code changes.
#
# Order for each request:
#   1. Server: X-Forwarded-Email from oauth2-proxy; laptop: gcloud account.
#   2. Active account with app access, or a member of the product or admin
#      list -> logged in, no window. A list member may view as someone else.
#   3. Otherwise the rejection page (default since 1.0.530), or the old password
#      window when options(shinymanager.entra_reject = FALSE) is set.
# The identity travels from ui(req) to the server as a one-time token in a
# hidden input; secure_server() redeems it and never evaluates its
# check_credentials argument for such a session, so the old user file is not
# opened.


# ----- Settings ---------------------------------------------------------------

#' Name of the running app, as used for app access
#'
#' @return Option `shinymanager.application`, else the folder name.
#' @noRd
entra_app_name <- function() {
  # ---- start ---- #
  getOption("shinymanager.application", default = basename(getwd()))
}


#' Whether people without identity or account are turned away
#'
#' @return TRUE unless `options(shinymanager.entra_reject = FALSE)` is set (default
#'   TRUE since 1.0.530, spec Q69).
#' @export
entra_reject_enabled <- function() {
  # ---- start ---- #
  isTRUE(getOption("shinymanager.entra_reject", TRUE))
}


# ----- Database ---------------------------------------------------------------

#' Register the pool the Entra login uses
#'
#' The dashboard template opens one pool per process for its own tables and
#' hands it over here, so its Entra sessions share one connection. Apps that
#' register nothing get a pool from entra_pool().
#'
#' @param pool Pool or DBI connection, or NULL to forget it.
#' @return The pool, invisibly.
#' @export
entra_set_pool <- function(pool) {
  # ---- start ---- #
  .entra_state$pool <- pool
  .entra_state$pool_failed_at <- NULL
  invisible(pool)
}


#' Pool for the Entra login, opened once per process
#'
#' Opened through Billomatics (Q76) with the tables of the login only. A
#' failure is remembered for five minutes so that every request does not try
#' again; meanwhile the app shows the login fallback or the rejection page.
#'
#' @param open Function opening the pool. Injected in tests.
#' @return Pool, or NULL if none can be opened.
#' @export
entra_pool <- function(open = entra_open_pool) {
  # ---- start ---- #
  pool <- .entra_state$pool
  if (!is.null(pool)) {
    # A pool its owner has closed (e.g. the template's onStop) is forgotten.
    closed <- (inherits(pool, "Pool") || inherits(pool, "DBIConnection")) &&
      !isTRUE(tryCatch(DBI::dbIsValid(pool), error = function(e) FALSE))
    if (!closed) return(pool)
    .entra_state$pool <- NULL
  }
  failed_at <- .entra_state$pool_failed_at
  if (!is.null(failed_at) && difftime(Sys.time(), failed_at, units = "secs") < 300) {
    return(NULL)
  }
  pool <- tryCatch(open(), error = function(e) {
    message("Entra login unavailable: ", conditionMessage(e))
    NULL
  })
  if (is.null(pool)) {
    .entra_state$pool_failed_at <- Sys.time()
    return(NULL)
  }
  .entra_state$pool <- pool
  pool
}


#' Open the login pool through Billomatics
#'
#' @return Pool.
#' @noRd
entra_open_pool <- function() {
  # ---- start ---- #
  if (!requireNamespace("Billomatics", quietly = TRUE)) {
    stop("package Billomatics is not installed", call. = FALSE)
  }
  keys <- Billomatics::authentication_process(c("postgresql"))
  Billomatics::postgres_connect(
    needed_tables = entra_needed_tables(),
    postgres_keys = keys$postgresql,
    update_local_tables = FALSE,
    # Laptop: the password of this app run, shared with key() (Q85).
    local_pw = entra_local_db_password()
  )
}


# ----- Identity of a request --------------------------------------------------

#' Identity of the person behind a request
#'
#' @param req Request from ui(req).
#' @param pool Login pool.
#' @param app_name App folder name.
#' @param email E-mail of the viewer; defaults to entra_viewer_email(req).
#' @param lists Product and admin list; read on demand.
#' @return Identity (entra_identity()) or NULL.
#' @export
entra_request_identity <- function(req, pool, app_name,
                                   email = entra_viewer_email(req),
                                   lists = NULL) {
  # ---- start ---- #
  if (!nzchar(email)) return(NULL)

  if (is.null(lists)) lists <- entra_read_lists()
  identity <- entra_resolve_identity(pool, email, app_name, lists)
  if (is.null(identity) || is.na(identity$list_role)) return(identity)

  # A list member may have asked to view as someone (?entra_view_as=<token>).
  view_as <- shiny::parseQueryString(req$QUERY_STRING %||% "")$entra_view_as
  target_email <- entra_redeem_view_as(view_as, email)
  if (is.null(target_email)) return(identity)

  accounts <- entra_list_accounts(pool, app_name)
  target <- accounts[accounts$email == target_email, , drop = FALSE]
  if (nrow(target) == 0) return(identity)
  entra_impersonate(identity, target)
}


# ----- UI ---------------------------------------------------------------------

entra_status_css <- "
  .entra-status { position: fixed; right: 16px; bottom: 12px; z-index: 1050;
                  background: rgba(255,255,255,.92); border: 1px solid #dde1e6;
                  border-radius: 4px; padding: 4px 8px; font-size: 12px; color: #555; }
  .entra-no-access { position: fixed; top: 0; left: 0; right: 0; z-index: 1060;
                     background: #f0ad4e; color: #222; font-weight: 600;
                     text-align: center; padding: 8px 16px; font-size: 14px; }
"

# Reload with a new query string, used by "als Person ansehen".
entra_search_js <- "
  Shiny.addCustomMessageHandler('shinymanager-entra-search', function(q) {
    window.location.search = q;
  });
"


#' Elements added to the app UI of an Entra session
#'
#' @param identity Identity of the request.
#' @param token One-time login token.
#' @return tagList: hidden token input, status line, no-access bar,
#'   `shinymanager_where("entra-pending")`. The server switches it to
#'   "application" once the token is redeemed, so apps waiting for
#'   "application" never start in a session without identity.
#' @export
entra_app_extras <- function(identity, token) {
  # ---- start ---- #
  shiny::tagList(
    shiny::tags$head(shiny::tags$style(shiny::HTML(entra_status_css))),
    shiny::tags$script(shiny::HTML(entra_search_js)),
    # autocomplete off: a browser restoring the input on Back would send an
    # already used token.
    shiny::tags$div(
      style = "display: none;",
      htmltools::tagQuery(shiny::textInput("entra_login_token", label = NULL, value = token))$
        find("input")$addAttrs(autocomplete = "off")$allTags()
    ),
    shiny::tags$div(
      class = "entra-status",
      entra_status_text(identity),
      if (!is.na(identity$list_role)) {
        shiny::tagList(" · ", shiny::actionLink("entra_view_as_open", "als Person ansehen"))
      }
    ),
    # Q66: viewing a person who cannot open this dashboard must be obvious.
    if (entra_viewing_without_access(identity)) {
      shiny::tags$div(
        class = "entra-no-access",
        paste0("Achtung: ", identity$viewed_as_name,
               " hat aktuell keinen Zugriff auf dieses Dashboard. Du siehst eine Vorschau.")
      )
    },
    shinymanager_where("entra-pending")
  )
}


#' Page for people who are turned away
#'
#' @param on_laptop TRUE when the app runs in an interactive R session and no
#'   gcloud account was found.
#' @return A page without password field (Q69).
#' @export
entra_rejection_ui <- function(on_laptop = FALSE) {
  # ---- start ---- #
  text <- if (isTRUE(on_laptop)) {
    shiny::tagList(
      "Kein Google-Login gefunden. Führe im Terminal ",
      shiny::tags$code("gcloud auth login"),
      " aus und starte die App neu."
    )
  } else {
    "Du hast keinen Zugriff auf dieses Dashboard. Wende dich an das Datenteam."
  }
  shiny::fluidPage(
    shiny::tags$div(
      style = "max-width: 520px; margin: 15vh auto; text-align: center; font-size: 16px;",
      shiny::tags$h3("Kein Zugriff"),
      shiny::tags$p(text)
    ),
    shinymanager_where("rejected")
  )
}


#' Entra part of secure_app() for one request
#'
#' @param request Request of ui(req).
#' @param ui The app UI, a tag list or function(req).
#' @param pool Login pool or NULL.
#' @param is_local TRUE in an interactive R session (laptop).
#' @param resolve Function building the identity. Injected in tests.
#' @return The app UI with the Entra elements, the rejection page, or NULL for
#'   the login fallback.
#' @noRd
entra_secure_request <- function(request, ui, pool = entra_pool(), is_local = interactive(),
                                 resolve = entra_request_identity) {
  # ---- start ---- #
  email <- tryCatch(entra_viewer_email(request, is_local = is_local), error = function(e) "")
  identity <- NULL
  if (nzchar(email) && !is.null(pool)) {
    identity <- tryCatch(
      resolve(request, pool, entra_app_name(), email = email),
      error = function(e) {
        message("Entra login failed: ", conditionMessage(e))
        NULL
      }
    )
  }
  if (is.null(identity)) {
    if (entra_reject_enabled()) return(entra_rejection_ui(on_laptop = is_local && !nzchar(email)))
    return(NULL)
  }

  # The UI first, so a slow ui() does not use up the token's lifetime.
  if (is.function(ui)) ui <- ui(request)
  token <- entra_issue_token(identity)
  shiny::tagList(ui, entra_app_extras(identity, token))
}


# ----- Server -----------------------------------------------------------------

#' Entra part of secure_server() for one session
#'
#' @param session Shiny session.
#' @param pool Login pool or NULL. Only opened for a session with token.
#' @param log Function writing the login log. Injected in tests.
#' @return reactiveValues with `user`, `permission`, `email`, `mode` for an
#'   Entra session; an empty reactiveValues for a session that was turned
#'   away or whose token expired; NULL for a password session.
#' @noRd
entra_secure_session <- function(session, pool = entra_pool(), log = entra_log_session) {
  # ---- start ---- #
  input <- session$input
  token <- shiny::isolate(input$entra_login_token)
  if (is.null(token)) {
    # The rejection page has no token and no password form to serve.
    if (entra_reject_enabled()) return(shiny::reactiveValues())
    return(NULL)
  }

  # A session with token never falls back to the password login of another
  # session in this process: user_name() and key() stay NULL unless the token
  # is redeemed below.
  session$userData$shinymanager_legacy_user_name <- function() NULL
  session$userData$shinymanager_legacy_key <- function() NULL

  identity <- entra_redeem_token(token)
  if (is.null(identity)) {
    shiny::showModal(shiny::modalDialog(
      "Deine Anmeldung ist abgelaufen. Bitte lade die Seite neu.",
      footer = shiny::actionButton("entra_reload", "Neu laden"), easyClose = FALSE
    ), session = session)
    shiny::observeEvent(input$entra_reload, session$reload())
    return(shiny::reactiveValues())
  }

  app_name <- entra_app_name()
  logged <- tryCatch({
    log(pool, identity, app_name)
    TRUE
  }, error = function(e) {
    message("Login log failed for ", app_name, ": ", conditionMessage(e))
    FALSE
  })
  # Every impersonation must be logged (analysis Q14): without the log entry
  # the view is not opened.
  if (!logged && identical(identity$mode, "impersonation")) {
    shiny::showModal(shiny::modalDialog(
      "Die Ansicht als andere Person konnte nicht protokolliert werden und wird deshalb nicht geöffnet.",
      footer = shiny::actionButton("entra_back", "Zurück zum Produktmodus"), easyClose = FALSE
    ), session = session)
    shiny::observeEvent(input$entra_back,
                        session$sendCustomMessage("shinymanager-entra-search", ""))
    return(shiny::reactiveValues())
  }

  entra_set_session_login(session, identity)
  if (!is.na(identity$list_role) && !is.null(pool)) entra_view_as_server(session, pool, identity)
  shiny::updateSelectInput(session, "shinymanager_where",
                           choices = "application", selected = "application")

  shiny::reactiveValues(user = identity$user, permission = identity$permission,
                        email = identity$email, mode = identity$mode)
}


#' Picker choices for "als Person ansehen", grouped by app access (Q66)
#'
#' @param accounts Result of entra_list_accounts(con, app_name).
#' @return Named list of two named lists (label -> e-mail), for
#'   selectizeInput() option groups. Empty groups are left out.
#' @export
entra_view_as_choices <- function(accounts) {
  # ---- start ---- #
  label <- paste0(accounts$full_name, " (", accounts$role_name, ")")
  with_access <- !is.na(accounts$has_app_access) & accounts$has_app_access
  # as.list(): a group with a single person must stay a group, not turn into a
  # plain option named after the group.
  groups <- list(
    "Mit Freigabe für dieses Dashboard" =
      as.list(stats::setNames(accounts$email[with_access], label[with_access])),
    "Ohne Freigabe" =
      as.list(stats::setNames(accounts$email[!with_access], label[!with_access]))
  )
  Filter(length, groups)
}


#' "als Person ansehen" for people on the product or admin list
#'
#' The choice reloads the page with a one-time view-as token; ui(req) checks
#' that the same person loads it and builds the impersonated identity.
#'
#' @param session Shiny session.
#' @param pool Login pool.
#' @param identity Identity of the session (a list member).
#' @return Invisible NULL.
#' @noRd
entra_view_as_server <- function(session, pool, identity) {
  # ---- start ---- #
  input <- session$input
  app_name <- entra_app_name()
  shiny::observeEvent(input$entra_view_as_open, {
    choices <- entra_view_as_choices(entra_list_accounts(pool, app_name))
    shiny::showModal(shiny::modalDialog(
      title = "Als Person ansehen",
      shiny::selectizeInput("entra_view_as_target", "Person", choices = choices,
                            options = list(placeholder = "Name eingeben",
                                           onInitialize = I("function() { this.setValue(''); }"))),
      footer = shiny::tagList(
        if (identical(identity$mode, "impersonation")) {
          shiny::actionButton("entra_view_as_reset", "Zurück zum Produktmodus")
        },
        shiny::modalButton("Abbrechen"),
        shiny::actionButton("entra_view_as_go", "Ansehen", class = "btn-primary")
      ),
      easyClose = TRUE
    ), session = session)
  })

  shiny::observeEvent(input$entra_view_as_go, {
    shiny::req(nzchar(input$entra_view_as_target %||% ""))
    token <- entra_issue_view_as(identity$email, input$entra_view_as_target)
    session$sendCustomMessage("shinymanager-entra-search", paste0("?entra_view_as=", token))
  })

  shiny::observeEvent(input$entra_view_as_reset, {
    session$sendCustomMessage("shinymanager-entra-search", "")
  })
  invisible(NULL)
}
