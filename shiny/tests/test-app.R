# Tests for the helper functions at the top of the Shiny app (app/app.R): the signed viewer context, the dataset folder lookup, the
# tissue map reader and its hit testing, the palette and the level ordering. app.R is sourced, which defines them and builds the app
# without running it.
#   docker run --rm -v "$PWD/shiny:/work:ro" --entrypoint Rscript data-visualizer-shiny /work/tests/test-app.R
args <- commandArgs(trailingOnly = FALSE)
here <- dirname(normalizePath(sub("^--file=", "", args[grep("^--file=", args)])))
source(file.path(here, "harness.R"))

work <- tempfile("shiny-test-")
dir.create(file.path(work, "tissue"), recursive = TRUE)
Sys.setenv(SHINY_SECRET = "test-secret", SHINY_DEV = "", PARQUET_DIR = file.path(work, "parquet"), TISSUE_DIR = file.path(work, "tissue"))
app <- new.env()
suppressPackageStartupMessages(sys.source(file.path(here, "..", "app", "app.R"), envir = app))

ID <- "3f2b8c1e-5a4d-4e6f-9b7a-1c2d3e4f5a6b"

# ---- the signed context -----------------------------------------------------------------------------------------------------------------

# A context made by the backend (services/viewer.ts signShinyContext) with the secret "test-secret" and an expiry in 2100, so a change
# to either side's format shows up here
BACKEND_CTX <- "eyJkYXRhc2V0X2lkIjoiM2YyYjhjMWUtNWE0ZC00ZTZmLTliN2EtMWMyZDNlNGY1YTZiIiwicGxvdHMiOlsiVU1BUCIsIlRpc3N1ZVBsb3QiXSwiY2FuX2Rvd25sb2FkIjp0cnVlLCJleHAiOjQxMDI0NDQ4MDB9.96c3b916f5852bdd13c653727b7300312e9d38c01ebdcb8d66a163c568ddfb96"

# Signs a payload the way the backend does, with the secret the app was started with
sign <- function(payload, secret = "test-secret") {
  body <- gsub("=+$", "", chartr("+/", "-_", openssl::base64_encode(charToRaw(jsonlite::toJSON(payload, auto_unbox = TRUE)))))
  paste0(body, ".", unclass(as.character(openssl::sha256(charToRaw(body), key = charToRaw(secret)))))
}
future <- as.numeric(Sys.time()) + 3600

# Runs the code with a variable of the app temporarily set to another value (on.exit does not work inside a test block)
with_app <- function(name, value, code) {
  old <- get(name, envir = app)
  assign(name, value, envir = app)
  tryCatch(code, finally = assign(name, old, envir = app))
}

test("a context signed by the backend is accepted", {
  payload <- app$verify_context(BACKEND_CTX)
  expect(!is.null(payload), "the backend's context was refused")
  expect_equal(payload$dataset_id, ID)
  expect_equal(as.character(unlist(payload$plots)), c("UMAP", "TissuePlot"))
})

test("a context made here in the same format is accepted too", {
  expect_equal(app$verify_context(sign(list(dataset_id = ID, plots = list("UMAP"), exp = future)))$dataset_id, ID)
})

test("a context signed with another secret, edited or cut short is refused", {
  expect(is.null(app$verify_context(sign(list(dataset_id = ID, plots = list(), exp = future), secret = "other"))))
  parts <- strsplit(BACKEND_CTX, ".", fixed = TRUE)[[1]]
  forged <- paste0(chartr("A", "B", parts[[1]]), ".", parts[[2]])
  expect(is.null(app$verify_context(forged)), "an edited payload was accepted")
  expect(is.null(app$verify_context(paste0(parts[[1]], ".", substr(parts[[2]], 1, 10)))), "a short signature was accepted")
  expect(is.null(app$verify_context(parts[[1]])), "an unsigned payload was accepted")
  expect(is.null(app$verify_context(paste0(BACKEND_CTX, ".extra"))), "extra parts were accepted")
})

test("an expired context, a missing one and junk are refused", {
  expect(is.null(app$verify_context(sign(list(dataset_id = ID, plots = list(), exp = as.numeric(Sys.time()) - 10)))))
  expect(is.null(app$verify_context(sign(list(dataset_id = ID, plots = list())))), "a context without an expiry was accepted")
  expect(is.null(app$verify_context(NULL)))
  expect(is.null(app$verify_context(c(BACKEND_CTX, BACKEND_CTX))))
  expect(is.null(app$verify_context("not a context")))
  expect(is.null(app$verify_context("")))
})

test("without SHINY_SECRET nothing verifies", {
  with_app("SECRET", "", expect(is.null(app$verify_context(BACKEND_CTX))))
})

test("same_string compares whole strings", {
  expect(app$same_string("abc", "abc"))
  expect(!app$same_string("abc", "abd"))
  expect(!app$same_string("abc", "abcd"))
  expect(!app$same_string("", "a"))
})

test("viewer_context gives the dataset and offered plots, and accepts a bare ?dataset= only in dev mode", {
  context <- app$viewer_context(list(ctx = BACKEND_CTX))
  expect_equal(context$dataset_id, ID)
  expect_equal(context$plots, c("UMAP", "TissuePlot"))
  expect(context$can_download, "the backend's can_download was not read")
  # a context without can_download (or with it false) never allows downloads
  expect(!app$viewer_context(list(ctx = sign(list(dataset_id = ID, plots = list(), exp = future))))$can_download)
  expect(!app$viewer_context(list(ctx = sign(list(dataset_id = ID, plots = list(), can_download = FALSE, exp = future))))$can_download)
  expect(is.null(app$viewer_context(list(dataset = ID))), "a bare dataset id was accepted outside dev mode")
  expect(is.null(app$viewer_context(list())))
  with_app("DEV", TRUE, {
    expect_equal(app$viewer_context(list(dataset = ID))$plots, character())
    # a valid context still wins over the bare id
    expect_equal(app$viewer_context(list(ctx = BACKEND_CTX, dataset = "other"))$dataset_id, ID)
  })
})

# ---- paths built from ids ---------------------------------------------------------------------------------------------------------------

test("dataset_dir only builds a path from a UUID, lowercased", {
  expect_equal(app$dataset_dir(ID), file.path(app$PARQUET_DIR, ID))
  expect_equal(app$dataset_dir(toupper(ID)), file.path(app$PARQUET_DIR, ID))
  for (bad in list(NULL, "", "../etc/passwd", paste0(ID, "/.."), "3f2b8c1e", c(ID, ID), NA_character_, paste0(ID, "\n"))) {
    expect(is.null(app$dataset_dir(bad)), paste("accepted", paste(deparse(bad), collapse = "")))
  }
})

test("TISSUE_PLOT_file finds the newest version of the dataset's map, and nothing else", {
  expect(is.null(app$TISSUE_PLOT_file(ID)), "found a map where there is none")
  for (name in c("_TISSUE_PLOT_v1.csv", "_TISSUE_PLOT_v2.csv", "_TISSUE_PLOT_v10.csv")) {
    file.create(file.path(work, "tissue", paste0(ID, name)))
  }
  file.create(file.path(work, "tissue", "11111111-5a4d-4e6f-9b7a-1c2d3e4f5a6b_TISSUE_PLOT_v99.csv"))
  file.create(file.path(work, "tissue", paste0(ID, "_TISSUE_PLOT_v3.csv.bak")))
  expect_equal(basename(app$TISSUE_PLOT_file(ID)), paste0(ID, "_TISSUE_PLOT_v10.csv"), "10 must beat 2")
  expect(is.null(app$TISSUE_PLOT_file("../x")))
  expect(is.null(app$TISSUE_PLOT_file(NULL)))
})

# ---- the tissue map ---------------------------------------------------------------------------------------------------------------------

write_map <- function(lines) {
  path <- tempfile(fileext = ".csv", tmpdir = work)
  writeLines(lines, path)
  path
}

test("read_TISSUE_PLOT reads a ggPlantmap table and orders each outline by point", {
  map <- app$read_TISSUE_PLOT(write_map(c(
    '"ROI.name","ROI.id","point","x","y"',
    '"B",2,1,5,5',
    '"A",1,2,1,0',
    '"A",1,1,0,0',
    '"A",1,3,1,1',
    '"B",2,2,6,5'
  )))
  expect(!is.null(map))
  expect_equal(names(map)[1:5], c("ROI.name", "ROI.id", "x", "y", "point"))
  expect_equal(map$ROI.id, c(1, 1, 1, 2, 2))
  expect_equal(map$point[map$ROI.id == 1], c(1, 2, 3))
  expect_equal(map$x[map$ROI.id == 1], c(0, 1, 1))
})

test("read_TISSUE_PLOT takes the rows as drawing order without a point column, and ignores the Level columns", {
  map <- app$read_TISSUE_PLOT(write_map(c("ROI.name,ROI.id,x,y,Level1", "A,1,0,0,x", "A,1,1,0,x", "B,2,5,5,y")))
  expect_equal(map$point, c(1, 2, 1))
})

test("read_TISSUE_PLOT refuses a file it cannot draw", {
  expect(is.null(app$read_TISSUE_PLOT(write_map(c("name,x,y", "A,1,2")))), "no ROI columns")
  expect(is.null(app$read_TISSUE_PLOT(write_map(c("ROI.name,ROI.id,x,y", "A,1,left,right")))), "text coordinates")
  expect(is.null(app$read_TISSUE_PLOT(write_map("ROI.name,ROI.id,x,y"))), "no rows")
  expect(is.null(suppressWarnings(app$read_TISSUE_PLOT(file.path(work, "missing.csv")))), "missing file")
  expect(is.null(app$read_TISSUE_PLOT(write_map(""))), "empty file")
})

test("read_TISSUE_PLOT drops rows with missing values", {
  map <- app$read_TISSUE_PLOT(write_map(c("ROI.name,ROI.id,x,y", "A,1,0,0", "A,1,,1", "A,1,2,2")))
  expect_equal(nrow(map), 2L)
})

square <- function(x0, y0, size) list(x = c(x0, x0 + size, x0 + size, x0), y = c(y0, y0, y0 + size, y0 + size))

test("point_in_polygon tells inside from outside, including a concave shape", {
  sq <- square(0, 0, 10)
  expect(app$point_in_polygon(5, 5, sq$x, sq$y))
  expect(!app$point_in_polygon(15, 5, sq$x, sq$y))
  expect(!app$point_in_polygon(5, -1, sq$x, sq$y))
  # an L shape: the notch at the top right is outside
  lx <- c(0, 10, 10, 5, 5, 0)
  ly <- c(0, 0, 5, 5, 10, 10)
  expect(app$point_in_polygon(2, 8, lx, ly))
  expect(app$point_in_polygon(8, 2, lx, ly))
  expect(!app$point_in_polygon(8, 8, lx, ly))
})

test("outline_at finds the outline under a point, the topmost where they overlap, and NULL on the background", {
  a <- square(0, 0, 10)
  b <- square(5, 5, 10)
  map <- data.frame(ROI.name = rep(c("A", "B"), each = 4), ROI.id = rep(c(1, 2), each = 4), x = c(a$x, b$x), y = c(a$y, b$y))
  expect_equal(app$outline_at(map, 2, 2)$ROI.name, "A")
  expect_equal(app$outline_at(map, 12, 12)$ROI.name, "B")
  expect_equal(app$outline_at(map, 7, 7)$ROI.name, "B", "the later outline is on top")
  expect(is.null(app$outline_at(map, 50, 50)))
  expect(is.null(app$outline_at(map, 2, 12)))
})

# ---- colors and ordering ----------------------------------------------------------------------------------------------------------------

test("contrast_with_white gives the WCAG ratio", {
  expect_equal(unname(app$contrast_with_white("#FFFFFF")), 1)
  expect_equal(round(unname(app$contrast_with_white("#000000"))), 21)
  expect_equal(round(unname(app$contrast_with_white("#767676")), 1), 4.5, "the classic lightest grey that passes 4.5:1")
})

test("ensure_contrast darkens only the colors that are too light, keeping their hue", {
  expect_equal(app$ensure_contrast(c("#0072B2", "#D55E00")), c("#0072B2", "#D55E00"), "colors that already pass are untouched")
  yellow <- app$ensure_contrast("#F0E442")
  expect(app$contrast_with_white(yellow) >= 3, "the yellow now has 3:1")
  expect(app$contrast_with_white(yellow) < 3.3, "and is not darkened more than needed")
  rgb <- grDevices::col2rgb(yellow)[, 1]
  expect(rgb[[1]] > rgb[[3]] && rgb[[2]] > rgb[[3]], "it is still a yellow (red and green well above blue)")
})

test("colorblind_palette gives colors that all reach 3:1 against white, as many as asked for", {
  for (n in c(8, 12, 36, 60)) {
    expect(all(app$contrast_with_white(app$colorblind_palette(n)) >= 3), paste("a color is too light for", n, "groups"))
  }
})

test("colorblind_palette gives n distinct colors, from a curated list up to 20 and Polychrome after", {
  for (n in c(1, 5, 8, 9, 36, 60)) {
    colors <- app$colorblind_palette(n)
    expect_equal(length(colors), n, paste("length for", n))
    expect(!anyNA(colors), paste("NA colors for", n))
  }
  expect_equal(length(unique(app$colorblind_palette(8))), 8L)
  expect_equal(length(unique(app$colorblind_palette(36))), 36L)
  expect(!"#000000" %in% app$colorblind_palette(8), "black is kept for labels")
  expect_equal(app$colorblind_palette(3), app$colorblind_palette(8)[1:3], "the first colors do not change with n")
})

test("the curated colors stay apart for the common kinds of color blindness", {
  # Machado et al. (2009) severity 1.0, on linear RGB
  sims <- list(
    protan = matrix(c(0.152286, 1.052583, -0.204868, 0.114503, 0.786281, 0.099216, -0.003882, -0.048116, 1.051998), 3, byrow = TRUE),
    deutan = matrix(c(0.367322, 0.860646, -0.227968, 0.280085, 0.672501, 0.047413, -0.011820, 0.042940, 0.968881), 3, byrow = TRUE),
    tritan = matrix(c(1.255528, -0.076749, -0.178779, -0.078411, 0.930809, 0.147602, 0.004733, 0.691367, 0.303900), 3, byrow = TRUE)
  )
  colors <- app$colorblind_palette(8)
  linear <- function(x) ifelse(x <= 0.04045, x / 12.92, ((x + 0.055) / 1.055)^2.4)
  srgb <- function(x) ifelse(x <= 0.0031308, 12.92 * x, 1.055 * x^(1 / 2.4) - 0.055)
  lin <- linear(grDevices::col2rgb(colors) / 255)
  for (name in names(sims)) {
    seen <- pmin(pmax(srgb(sims[[name]] %*% lin), 0), 1)
    lab <- grDevices::convertColor(t(seen), from = "sRGB", to = "Lab")
    smallest <- min(dist(lab))
    expect(smallest >= 15, sprintf("two of the first 8 colors are only %.1f apart under %s", smallest, name))
  }
})

test("sort_clusters sorts numbers as numbers and anything else as text, once each", {
  expect_equal(app$sort_clusters(c("10", "2", "1", "2")), c("1", "2", "10"))
  expect_equal(app$sort_clusters(c("b", "a", "10")), c("10", "a", "b"))
  expect_equal(app$sort_clusters(c(3, 1, 2)), c("1", "2", "3"))
})

test("ordered_levels follows the object's factor levels, then sorts the rest", {
  levels <- data.frame(column = c("type", "type", "type", "other"), level_idx = c(2, 0, 1, 0), level = c("C", "A", "B", "Z"))
  expect_equal(app$ordered_levels(levels, "type", c("C", "A", "B")), c("A", "B", "C"))
  # values the table does not list come last, sorted; levels with no cells are dropped
  expect_equal(app$ordered_levels(levels, "type", c("B", "X", "D")), c("B", "D", "X"))
  # a column that was not a factor, or a dataset with no table, is sorted
  expect_equal(app$ordered_levels(levels, "unlisted", c("10", "2")), c("2", "10"))
  expect_equal(app$ordered_levels(NULL, "type", c("b", "a")), c("a", "b"))
})

# ---- accessibility ----------------------------------------------------------------------------------------------------------------------

test("list_text names the values, and counts the rest when there are many", {
  expect_equal(app$list_text(c("a", "b")), "a, b")
  expect_equal(app$list_text(1:3), "1, 2, 3")
  expect_equal(app$list_text(letters[1:10]), "a, b, c, d, e, f, g, h and 2 more")
  expect_equal(app$list_text(letters[1:10], max = 3), "a, b, c and 7 more")
})

test("decorative_icon hides the icon from screen readers without the ARIA that conflicts with that", {
  html <- as.character(app$decorative_icon("download"))
  expect(grepl("fa-download", html), "the icon is still the download icon")
  expect(grepl('aria-hidden="true"', html, fixed = TRUE), "the icon is hidden from screen readers")
  expect(!grepl("role=", html, fixed = TRUE), "role=presentation (not allowed with a label) is gone")
  expect(!grepl("aria-label", html, fixed = TRUE), "the 'download icon' label is gone")
})

test("every plot kind has a help text and a help link (the (?) and Help under each chart)", {
  kinds <- c(app$SUPPORTED_PLOTS, "TissueCells")
  expect_equal(sort(names(app$PLOT_HELP)), sort(kinds))
  expect(all(nzchar(app$PLOT_HELP)), "a help text is empty")
  expect(grepl("^https?://", app$HELP_URL), "the help link is not a web address")
})

test("the page declares its language and title, and has a live region for what Update plots did", {
  # The page as Shiny serves it (the title and lang are only added when it is rendered; renderPage is internal, but it is what shinyApp calls)
  html <- paste(shiny:::renderPage(app$ui), collapse = "")
  expect(grepl('<html lang="en"', html, fixed = TRUE), "the page declares its language")
  expect(grepl("<title>Interactive plots</title>", html, fixed = TRUE), "the page has a title")
  expect(grepl('role="status"', html, fixed = TRUE) && grepl('aria-live="polite"', html, fixed = TRUE), "a polite status region exists")
  expect(grepl('id="update_status"', html, fixed = TRUE), "the region shows update_status")
})

test("the keyboard focus styles reach the controls that had none, and the remove x is a big enough target", {
  for (selector in c(
    ".selectize-input.focus",
    ".form-control:focus",
    ".btn:focus-visible",
    "summary:focus-visible",
    "plugin-remove_button .item .remove"
  )) {
    expect(grepl(selector, app$STYLE, fixed = TRUE), paste("no focus style for", selector))
  }
})

# ---- DuckDB limits ------------------------------------------------------------------------------------------------------------------------

test("duckdb_settings changes nothing unless the limits are set", {
  expect_equal(app$duckdb_settings("", ""), character())
})

test("duckdb_settings turns the memory limit and thread count into statements, with a folder to spill into", {
  statements <- app$duckdb_settings("1500MB", "2")
  expect_equal(statements[[1]], "SET memory_limit = '1500MB'")
  expect(grepl("^SET temp_directory = '", statements[[2]]), "no temp_directory")
  expect_equal(statements[[3]], "SET threads = 2")
  expect_equal(app$duckdb_settings("2 GB", "")[[1]], "SET memory_limit = '2 GB'")
})

test("duckdb_settings ignores values that are not a size or a whole number, with a warning", {
  warned <- character()
  statements <- withCallingHandlers(
    app$duckdb_settings("1500; DROP TABLE x", "0"),
    warning = function(w) {
      warned <<- c(warned, conditionMessage(w))
      invokeRestart("muffleWarning")
    }
  )
  expect_equal(statements, character())
  expect_equal(length(warned), 2L)
  expect(any(grepl("DUCKDB_MEMORY_LIMIT", warned)) && any(grepl("DUCKDB_THREADS", warned)), "the warnings do not name the variables")
})

test("the statements work on a real DuckDB connection, and a query still runs under a small limit", {
  con <- DBI::dbConnect(duckdb::duckdb())
  for (statement in app$duckdb_settings("300MB", "1")) {
    DBI::dbExecute(con, statement)
  }
  expect_equal(DBI::dbGetQuery(con, "SELECT current_setting('threads') AS v")$v, 1)
  expect(grepl("MB|MiB", DBI::dbGetQuery(con, "SELECT current_setting('memory_limit') AS v")$v), "the memory limit was not applied")
  expect_equal(DBI::dbGetQuery(con, "SELECT sum(i) AS s FROM range(1000000) t(i)")$s, 499999500000)
  DBI::dbDisconnect(con, shutdown = TRUE)
})

test("parse_gene_list splits pasted text, matches names ignoring case and reports the ones the dataset lacks", {
  known <- c("Isg15", "Mx1", "Stat1", "Irf7")
  r <- app$parse_gene_list("isg15, MX1;stat1\nnope  Isg15", known)
  expect_equal(r$genes, c("Isg15", "Mx1", "Stat1"))
  expect_equal(r$missing, "nope")
  expect_equal(app$parse_gene_list("", known)$genes, character())
})

test("group_scores gives each group's mean then median per cell, on the scale of a single gene", {
  expr <- cbind(a = c(0, 2, 4), b = c(2, 2, 0), c = c(1, 1, 7))
  s <- app$group_scores(expr, list(G1 = c("a", "b"), G2 = "c", G3 = c("a", "b", "c")))
  expect_equal(colnames(s), c("G1, mean", "G1, median", "G2, mean", "G2, median", "G3, mean", "G3, median"))
  expect_equal(s[, "G1, mean"], c(1, 2, 2))
  expect_equal(s[, "G1, median"], c(1, 2, 2))
  expect_equal(s[, "G2, mean"], c(1, 1, 7))
  expect_equal(s[, "G2, median"], c(1, 1, 7))
  expect_equal(s[, "G3, mean"], c(1, 5 / 3, 11 / 3))
  expect_equal(s[, "G3, median"], c(1, 2, 4))
  expect_equal(dim(app$group_scores(expr[1, , drop = FALSE], list(G1 = "a"))), c(1L, 2L))
})

test("scatter_ncol is about square, and odd with groups so each pair stays on a row", {
  expect_equal(app$scatter_ncol(5), 3)
  expect_equal(app$scatter_ncol(5, TRUE), 3)
  expect_equal(app$scatter_ncol(9, TRUE), 3)
  expect_equal(app$scatter_ncol(13, TRUE), 5)
})

unlink(work, recursive = TRUE)
finish()
