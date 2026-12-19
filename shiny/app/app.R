# Interactive plots for one dataset, read from the Parquet files in <PARQUET_DIR>/<dataset id>/ (see ../README.md).
#
# Who may see what is decided by Express, which proxies requests here only for permitted users. Shiny Server does not pass request
# headers to the app, so Express puts a signed context in the iframe URL (?ctx=<base64url JSON>.<hex HMAC-SHA256>, made with the
# SHINY_SECRET shared with Express): the dataset id and the plots the dataset offers. The signature means
# the browser can read it but not change it, so a viewer cannot switch to another dataset by editing the URL.
# For local development without the proxy, set SHINY_DEV=1 to also accept ?dataset=<uuid> in the URL.
library(shiny)
library(DBI)
library(duckdb)
library(jsonlite)
library(openssl)
library(ggplot2)
library(scattermore)
library(patchwork)
library(ggPlantmap)

PARQUET_DIR <- Sys.getenv("PARQUET_DIR", "/data/parquet")
# Tissue maps the editors upload (backend/src/services/storage.ts names them <dataset id>_TISSUE_PLOT_v<version>.csv)
TISSUE_DIR <- Sys.getenv("TISSUE_DIR", "/data/tissue")
SECRET <- Sys.getenv("SHINY_SECRET")
DEV <- identical(Sys.getenv("SHINY_DEV"), "1")
UUID_RE <- "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"

# SQL statements that apply DUCKDB_MEMORY_LIMIT (for example 1500MB) and DUCKDB_THREADS to a session's DuckDB connection. Each session has
# its own, and DuckDB's defaults are every core and 80% of the machine's RAM per connection, which a few viewers of a large dataset can add
# up to more than a container's memory limit (docker-compose.prod.yml sets both variables). With neither set nothing changes. A value that
# is not valid is ignored with a warning, so one typo in the environment does not break every session
duckdb_settings <- function(memory_limit = Sys.getenv("DUCKDB_MEMORY_LIMIT"), threads = Sys.getenv("DUCKDB_THREADS")) {
  statements <- character()
  if (nzchar(memory_limit)) {
    if (grepl("^[0-9]+(\\.[0-9]+)? ?[KMGT]i?B$", memory_limit)) {
      # Past the limit DuckDB writes to disk instead of failing, but its default folder is next to the app, which is not writable
      spill <- gsub("'", "''", tempdir(), fixed = TRUE)
      statements <- c(statements, sprintf("SET memory_limit = '%s'", memory_limit), sprintf("SET temp_directory = '%s'", spill))
    } else {
      warning("Ignoring DUCKDB_MEMORY_LIMIT=", memory_limit, ": expected a size such as 1500MB or 2GB", call. = FALSE)
    }
  }
  if (nzchar(threads)) {
    if (grepl("^[1-9][0-9]*$", threads)) {
      statements <- c(statements, sprintf("SET threads = %s", threads))
    } else {
      warning("Ignoring DUCKDB_THREADS=", threads, ": expected a whole number", call. = FALSE)
    }
  }
  statements
}

# Dataset folder for an id, or NULL unless the id is a UUID (it becomes part of a path, so nothing else may through)
dataset_dir <- function(dataset_id) {
  if (is.null(dataset_id) || length(dataset_id) != 1 || !grepl(UUID_RE, dataset_id)) {
    return(NULL)
  }
  file.path(PARQUET_DIR, tolower(dataset_id))
}

# Whether two strings are equal, looking at every byte so the time taken does not reveal how much of a signature was right
same_string <- function(a, b) {
  a <- as.integer(charToRaw(a))
  b <- as.integer(charToRaw(b))
  length(a) == length(b) && sum(a != b) == 0
}

# The payload (a list) of a context made by Express, or NULL if it is missing, forged, malformed or expired
verify_context <- function(token) {
  if (is.null(token) || length(token) != 1 || !nzchar(SECRET)) {
    return(NULL)
  }
  parts <- strsplit(token, ".", fixed = TRUE)[[1]]
  if (length(parts) != 2) {
    return(NULL)
  }
  # as.character keeps the "hash" class, which would make an equality test fail even for equal text, so drop it
  expected <- unclass(as.character(sha256(charToRaw(parts[[1]]), key = charToRaw(SECRET))))
  if (!same_string(expected, parts[[2]])) {
    return(NULL)
  }
  b64 <- chartr("-_", "+/", parts[[1]])
  b64 <- paste0(b64, strrep("=", (4 - nchar(b64) %% 4) %% 4))
  payload <- tryCatch(fromJSON(rawToChar(base64_decode(b64)), simplifyVector = FALSE), error = function(e) NULL)
  if (is.null(payload) || !is.numeric(payload$exp) || payload$exp < as.numeric(Sys.time())) {
    return(NULL)
  }
  payload
}

# Who is looking at what: list(dataset_id, plots, can_download) from the signed ctx in the URL, or NULL if there is none that is valid.
# can_download is whether the viewer has DOWNLOAD access or above (a context without it means no).
# With SHINY_DEV=1 a bare ?dataset=<uuid> is accepted too (every plot, downloads allowed)
viewer_context <- function(query) {
  payload <- verify_context(query$ctx)
  if (!is.null(payload)) {
    return(list(dataset_id = payload$dataset_id, plots = as.character(unlist(payload$plots)), can_download = isTRUE(payload$can_download)))
  }
  if (DEV && !is.null(query$dataset)) {
    return(list(dataset_id = query$dataset, plots = character(), can_download = TRUE))
  }
  NULL
}

`%||%` <- function(a, b) if (is.null(a)) b else a

# The dataset's current tissue map file (a CSV of a ggPlantmap table), or NULL when none was uploaded or the id is not a UUID
TISSUE_PLOT_file <- function(dataset_id) {
  if (is.null(dataset_id) || length(dataset_id) != 1 || !grepl(UUID_RE, dataset_id)) {
    return(NULL)
  }
  files <- list.files(TISSUE_DIR, pattern = sprintf("^%s_TISSUE_PLOT_v[0-9]+\\.csv$", tolower(dataset_id)), full.names = TRUE)
  if (length(files) == 0) {
    return(NULL)
  }
  files[which.max(as.integer(sub(".*_v([0-9]+)\\.csv$", "\\1", files)))]
}

# A tissue map as a ggPlantmap table (a tibble with one row per outline vertex: ROI.name, ROI.id, point, x, y), or NULL if the file
# cannot be read. ROI.name names the cell type an outline stands for, which has to match the cell labels of the dataset to get a color.
# Without `point` the rows are taken to be in drawing order; without ROI.name the outlines cannot be matched, so the file is refused.
read_TISSUE_PLOT <- function(path) {
  raw <- tryCatch(read.csv(path, check.names = FALSE, stringsAsFactors = FALSE), error = function(e) NULL)
  if (is.null(raw) || !all(c("ROI.name", "ROI.id", "x", "y") %in% names(raw))) {
    return(NULL)
  }
  map <- data.frame(
    ROI.name = as.character(raw$ROI.name),
    ROI.id = raw$ROI.id,
    x = suppressWarnings(as.numeric(raw$x)),
    y = suppressWarnings(as.numeric(raw$y)),
    stringsAsFactors = FALSE
  )
  map$point <- if ("point" %in% names(raw)) raw$point else ave(seq_len(nrow(map)), map$ROI.id, FUN = seq_along)
  map <- map[stats::complete.cases(map), , drop = FALSE]
  if (nrow(map) == 0) {
    return(NULL)
  }
  dplyr::as_tibble(map[order(map$ROI.id, map$point), ])
}

# Whether the point (px, py) is inside the polygon with these corners (ray casting: count the edges a ray to the right crosses)
point_in_polygon <- function(px, py, x, y) {
  j <- c(length(x), seq_len(length(x) - 1))
  sum(((y > py) != (y[j] > py)) & (px < (x[j] - x) * (py - y) / (y[j] - y) + x)) %% 2 == 1
}

# The outline of a tissue map table under the point (px, py), as the first row of its vertices, or NULL; where outlines overlap, the one
# drawn last (the one on top) wins
outline_at <- function(map, px, py) {
  hit <- NULL
  for (part in split(map, map$ROI.id)) {
    if (px >= min(part$x) && px <= max(part$x) && py >= min(part$y) && py <= max(part$y) && point_in_polygon(px, py, part$x, part$y)) {
      hit <- part[1, , drop = FALSE]
    }
  }
  hit
}

# The columns that label the cells: the annotations (cell type names) when the data has them, else the cluster numbers. They are what
# the cell type picker filters on and what the plots color, group and label by.
ANNOTATION_COL <- "seurat_annotations"
CLUSTER_COL <- "seurat_clusters"
# The column the tissue plot averages by: its values are matched to the ROI.name of the tissue map. Without it the cell labels are used.
TISSUE_COL <- "tissue_type"
# Most charts one UMAP or PCA plot can fan out into, one per picked group by column
MAX_GROUP_PLOTS <- 8
# Gene groups of the UMAP and PCA: the most groups one chart can hold (each is a panel like a gene)
MAX_GENE_GROUPS <- 8
# Image formats a chart can be saved as (file extension = button label), for viewers with DOWNLOAD access or above
DOWNLOAD_FORMATS <- c(png = "PNG", pdf = "PDF", svg = "SVG")
# Columns with more distinct values than this are not offered to group or split the UMAP and PCA by
MAX_GROUPS <- 50

# Dot plots: the most graphs one can fan out into (one per gene), the most rows a graph draws, the joiner of the values of several y
# columns (rows are all the combinations that have cells), and the axis value that stands for the genes
MAX_DOT_PLOTS <- 20
MAX_DOT_ROWS <- 50
DOT_JOIN <- " \u00b7 "
GENE_AXIS <- "(genes)"

# Limits of the chart width box (px)
MIN_CHART_WIDTH <- 300
MAX_CHART_WIDTH <- 1200

# The heatmap has a column per cell; above this many cells it draws a random sample
MAX_HEATMAP_CELLS <- 20000

# Colors for groups that stay apart for people with red-green or blue-yellow color blindness. Okabe-Ito alone does not manage it on a white
# chart: its yellow, orange and sky blue are too light for 3:1 contrast and darkening them turns orange and yellow into near-twins. So these
# 20 were picked by greedy farthest-point search, each one the color furthest (CIELAB distance) from all the earlier ones as seen under
# normal vision and simulated protanopia, deuteranopia and tritanopia (Machado et al. 2009), every one at least 3:1 against white
# (WCAG 1.4.11). The first 4 are Okabe-Ito's blue, vermillion, green and purple. Any prefix is the best set of that size, and black and grey
# are left out because the labels and the cells that are not picked use them. Past 8 groups some pairs get close; no palette can avoid that
COLORBLIND_COLORS <- c(
  "#0072B2",
  "#D55E00",
  "#009E73",
  "#CC79A7",
  "#8700F0",
  "#693C1E",
  "#9678FF",
  "#960069",
  "#FF005A",
  "#4B3CB4",
  "#A5004B",
  "#870F87",
  "#964B0F",
  "#5A783C",
  "#E12DC3",
  "#874BF0",
  "#5A96E1",
  "#5A0FC3",
  "#B44B87",
  "#FF2D78"
)

# n colors: the list above for up to 20 groups, then Polychrome 36 (stretched for more than 36), darkened to 3:1 against white
colorblind_palette <- function(n) {
  if (n <= length(COLORBLIND_COLORS)) {
    return(COLORBLIND_COLORS[seq_len(n)])
  }
  polychrome <- unname(palette.colors(36, "Polychrome 36"))
  ensure_contrast(if (n <= 36) polychrome[seq_len(n)] else colorRampPalette(polychrome)(n))
}

# WCAG contrast ratio of colors against white (the chart background)
contrast_with_white <- function(colors) {
  rgb <- col2rgb(colors) / 255
  linear <- ifelse(rgb <= 0.03928, rgb / 12.92, ((rgb + 0.055) / 1.055)^2.4)
  1.05 / (0.2126 * linear[1, ] + 0.7152 * linear[2, ] + 0.0722 * linear[3, ] + 0.05)
}

# Darkens (mixes with black) each color whose contrast with white is under `min`, keeping its hue, so points and legend swatches stay visible
# on the white chart (WCAG 1.4.11 asks 3:1). Okabe-Ito's yellow, orange and sky blue, and many of Polychrome's colors, are too light as they are
ensure_contrast <- function(colors, min = 3) {
  vapply(
    colors,
    function(color) {
      for (kept in seq(1, 0.02, by = -0.02)) {
        mixed <- rgb(t(col2rgb(color) * kept), maxColorValue = 255)
        if (contrast_with_white(mixed) >= min) {
          return(mixed)
        }
      }
      "#000000"
    },
    character(1),
    USE.NAMES = FALSE
  )
}

# Splits pasted text (comma, semicolon, space or line separated) into gene names, and matches them to the dataset's names ignoring case.
# Returns the names as the dataset writes them (once each) and the ones it does not have
parse_gene_list <- function(text, known) {
  words <- unique(Filter(nzchar, strsplit(paste(text, collapse = "\n"), "[,;[:space:]]+")[[1]]))
  hit <- match(toupper(words), toupper(known))
  list(genes = unique(known[hit[!is.na(hit)]]), missing = words[is.na(hit)])
}

# A group's scores for every cell: the mean and the median of the log-normalized expression of its genes, both on the scale of a single
# gene. expr is a cells x genes matrix with the genes as column names, groups a named list of gene vectors; returns a cells x (2 x groups)
# matrix with each group's mean then its median ("<name>, mean", "<name>, median")
group_scores <- function(expr, groups) {
  cols <- list()
  for (name in names(groups)) {
    m <- expr[, groups[[name]], drop = FALSE]
    cols[[paste0(name, ", mean")]] <- rowMeans(m)
    cols[[paste0(name, ", median")]] <- if (ncol(m) == 1) m[, 1] else apply(m, 1, median)
  }
  matrix(unlist(cols), nrow = nrow(expr), dimnames = list(NULL, names(cols)))
}

# Columns of the UMAP and PCA chart's grid: about square, and odd when groups are drawn, so that after the reference panel each group's
# mean and median panels stay side by side on one row
scatter_ncol <- function(panels, groups = FALSE) {
  n <- ceiling(sqrt(panels))
  if (groups && n %% 2 == 0) n + 1L else n
}

# Columns of cells.parquet that are not metadata to color by
# Width in pixels of a UMAP or PCA chart while genes are picked
GENE_CHART_WIDTH <- 1200L
COORD_RE <- "^(umap|pca)_[0-9]+$"

# Tells the page that embeds us how tall our content is, so its iframe can grow to fit it (the parent checks the message came from this
# frame). It must wait for the document: this script sits in <head>, where document.body does not exist yet.
REPORT_HEIGHT_JS <- "
document.addEventListener('DOMContentLoaded', function () {
  var last = 0;
  function report() {
    var h = Math.ceil(document.body.getBoundingClientRect().height) + 24;
    if (h !== last && window.parent !== window) { last = h; window.parent.postMessage({ type: 'viewer-height', height: h }, '*'); }
  }
  new ResizeObserver(report).observe(document.body);
  report();
});
"

# Plots this viewer can draw, by the names the dataset page uses (commons/dataset.ts); UMAP is what shows unless the page asks for more
SUPPORTED_PLOTS <- c("UMAP", "PCA", "ViolinPlot", "DotPlot", "Heatmap", "TissuePlot")

# Cluster ids are usually numbers stored as text: order them 2 before 10
sort_clusters <- function(x) {
  x <- unique(as.character(x))
  if (!anyNA(suppressWarnings(as.numeric(x)))) x[order(as.numeric(x))] else sort(x)
}

# Values in the order of their column's factor levels in the Seurat object (column_levels.parquet, read into `table`); values it does not
# list, or all of them for a column that was not a factor or a dataset without the file, are sorted by sort_clusters
ordered_levels <- function(table, column, values) {
  values <- unique(as.character(values))
  known <- if (is.null(table)) character() else table$level[table$column == column][order(table$level_idx[table$column == column])]
  c(intersect(known, values), sort_clusters(setdiff(values, known)))
}

# html/body: the parent sizes the iframe to the content, so the page itself never scrolls. .options-row lays out the option controls; the
# rest paints the Update plots button, the chart width box and the label checkbox in the accent color.
ACCENT <- "#103819"
# Where the Help link under each chart points: the documentation page
HELP_URL <- Sys.getenv(
  "HELP_URL",
  "https://docs.google.com/document/d/1VB1B6OtJmUqrp9LV7py-gPYMQm0WqmPKwHOjb4I01S0/edit?pli=1&tab=t.h5arv6ibis4c#heading=h.h1961yf13ari"
)

# What each plot is, shown by the (?) under it
PLOT_HELP <- c(
  UMAP = "UMAP: a 2D map of the cells, where cells with similar expression sit close together. The axes (umap_1, umap_2) are coordinates in that map: they have no units, only distances between nearby cells mean something, and the far-apart positions of groups do not. Cells are colored by group; with genes picked, a panel per gene colors the cells by expression (darker is higher; the log-normalized expression, the same scale as the violin plot) next to the same map colored by group. A gene group (Add group, then paste its genes) gets a panel too, as a pair of panels (the mean and the median log-normalized expression of its genes) on the same scale as the genes, to show how active a pathway is rather than one gene.",
  PCA = "PCA: the cells on the first two principal components (pca_1, pca_2), the two directions in which their expression varies most; pca_1 captures the most variation. The axes have no units, and a cell's position is a weighted combination of the expression of many genes. Cells are colored by group; with genes picked, a panel per gene colors the cells by expression (darker is higher; the log-normalized expression, the same scale as the violin plot) next to the same map colored by group. A gene group (Add group, then paste its genes) gets a panel too, as a pair of panels (the mean and the median log-normalized expression of its genes) on the same scale as the genes, to show how active a pathway is rather than one gene.",
  ViolinPlot = "Violin plot: the distribution of a gene's expression in each cluster. The x axis is the cluster and the y axis is the expression, the log-normalized value of each cell (the log of its counts for the gene as a share of all its counts, so cells with different sequencing depth compare; zero means the gene was not detected). A wider violin means more cells at that expression level, and every violin is scaled to the same maximum width. A gene group (Add group, then paste its genes) is drawn as two panels, its mean and its median expression across the genes, as if they were genes: each cell's value is the mean or the median of the log-normalized expression of the group's genes.",
  DotPlot = "Dot plot: a dot per gene (x axis) and cluster (y axis). Its size is the percent of the cluster's cells that express the gene (expression above zero). Its color is the average expression in the cluster (the mean of the cells' normalized counts, on a log scale) scaled for each gene across the clusters shown: 0 is the gene's average over those clusters, positive is higher, negative is lower, in standard deviations, limited to between -2.5 and 2.5. Colors compare clusters for one gene, not different genes. A gene group (Add group, then paste its genes) is drawn as two dots or rows, its mean and its median expression across the genes, as if they were genes: the score of a cell is the mean or the median of the log-normalized expression of the group's genes, \"expressing\" means a score above zero, and the color is the average of the exponentiated score.",
  Heatmap = "Heatmap: a row per gene and a column per cell, grouped by the column picked in Group by (the colored bar above shows the groups). Colors show the scaled expression of the gene in the cell: the log-normalized expression centered on the gene's average and divided by its standard deviation (Seurat's ScaleData, as stored in the object, the same values as DoHeatmap), so 0 is average, positive is above and negative is below. Colors compare cells for one gene, not different genes. Above a set number of cells a random sample is drawn. A gene group (Add group, then paste its genes) is drawn as two rows, its mean and its median expression across the genes, as if they were genes: the score of a cell is the mean or the median of the log-normalized expression of the group's genes, scaled across the drawn cells (the same z-score, as a group is not in the object's scale.data).",
  TissuePlot = "Tissue plot: the tissue map with each outline filled with the average expression of the gene in the matching cell type. The value is the log of the cell type's mean normalized count (the same average as the dot plot, on a log scale; not scaled across cell types), darker is higher; outlines with no matching cell type are grey. The table below lists the values and the percent of cells expressing. A gene group (Add group, then paste its genes) is drawn as two panels, its mean and its median expression across the genes, as if they were genes: the cell score is the mean or the median of the log-normalized expression of the group's genes, averaged like a gene.",
  TissueCells = "Tissue map with cell types: each outline of the tissue map filled with its cell type; outlines with no matching cell type are grey."
)

STYLE <- paste0(
  "
html, body { overflow-y: hidden; }
.chart-help { position: relative; display: inline-block; }
.chart-help-icon { border: 0; background: none; padding: 0 2px; color: #337ab7; font-size: 16px; line-height: 1; cursor: help; }
.chart-help-tip { display: none; position: absolute; left: 0; bottom: 130%; z-index: 20; width: 300px; max-width: 80vw; padding: 8px 10px; border-radius: 4px; background: #222; color: #fff; font-size: 12px; line-height: 1.4; }
.chart-help:hover .chart-help-tip, .chart-help-icon:focus + .chart-help-tip { display: block; }
#generate { background-color: ",
  ACCENT,
  "; border-color: ",
  ACCENT,
  "; color: #fff; }
#generate:hover, #generate:focus, #generate:active { background-color: ",
  ACCENT,
  "; border-color: ",
  ACCENT,
  "; filter: brightness(1.25); }
.options-row { display: flex; flex-wrap: wrap; gap: 0 30px; }
.options-row > .shiny-html-output { display: contents; }
.options-row > .accent, .options-row .shiny-panel-conditional { width: calc((100% - 90px) / 4); } /* the width of a column in the row above */
.accent input[type=checkbox] { accent-color: ",
  ACCENT,
  "; }
/* Visible keyboard focus: the selectize boxes and the number boxes had none or a faint one */
.selectize-input.focus, .form-control:focus, .btn:focus-visible, summary:focus-visible { outline: 2px solid ",
  ACCENT,
  " !important; outline-offset: 2px; box-shadow: none; } /* !important: the selectize and Bootstrap styles set outline: none */
/* The x that removes a picked item is a target of at least 24 x 24 px (it was 19 x 22) */
.selectize-control.plugin-remove_button .item { min-height: 24px; }
.selectize-control.plugin-remove_button .item .remove { min-width: 24px; min-height: 24px; display: inline-flex; align-items: center; justify-content: center; }
summary { cursor: pointer; }
"
)

# "a, b, c and 2 more": at most `max` of the values, for the text descriptions of the charts
list_text <- function(x, max = 8) {
  x <- as.character(x)
  if (length(x) > max) paste0(paste(head(x, max), collapse = ", "), " and ", length(x) - max, " more") else paste(x, collapse = ", ")
}

# A Font Awesome icon that screen readers skip. shiny::icon() labels its icon ("download icon") and also marks it role="presentation",
# which ARIA does not allow together; the buttons beside the icons already say what they do
decorative_icon <- function(name) {
  ic <- icon(name)
  ic$attribs$role <- NULL
  ic$attribs[["aria-label"]] <- NULL
  ic$attribs[["aria-hidden"]] <- "true"
  ic
}

ui <- fluidPage(
  lang = "en",
  title = "Interactive plots",
  tags$head(
    tags$style(HTML(STYLE)),
    # the parent sizes the iframe to the content, so the page itself never scrolls
    tags$script(HTML(REPORT_HEIGHT_JS))
  ),
  # Two labelled regions with a heading each (hidden on screen), so a screen reader can jump between the options and the charts
  tags$section(
    `aria-labelledby` = "options-heading",
    tags$h2(id = "options-heading", class = "sr-only", "Plot options"),
    fluidRow(
      column(3, uiOutput("plot_picker")),
      column(3, uiOutput("gene_picker")),
      column(3, uiOutput("cell_type_picker")),
      column(
        3,
        div(
          class = "accent",
          numericInput(
            "chart_size",
            "Chart width (px, 300 to 1200)",
            value = 600,
            min = MIN_CHART_WIDTH,
            max = MAX_CHART_WIDTH,
            step = 50,
            width = "100%"
          )
        )
      )
    ),
    # Gene groups: each scores the mean and the median expression of its genes and is drawn like a pair of genes by every plot
    uiOutput("gene_group_section"),
    # Chart options, in the same four columns as the pickers above; the button applies everything
    # A flex row rather than grid columns, so the controls that are hidden (group by and split by without a UMAP or PCA) free their space
    div(
      class = "options-row",
      uiOutput("group_picker"),
      uiOutput("split_picker"),
      uiOutput("split_order_picker"),
      uiOutput("label_option"),
      uiOutput("na_cutoff_picker"),
      uiOutput("violin_options"),
      uiOutput("dot_options")
    ),
    fluidRow(
      column(12, actionButton("generate", "Update plots", class = "btn-primary")),
      # Read out by screen readers after every press of the button (Bootstrap's sr-only hides it on screen)
      column(12, div(class = "sr-only", role = "status", `aria-live` = "polite", textOutput("update_status", inline = TRUE)))
    )
  ),
  tags$section(
    `aria-labelledby` = "charts-heading",
    tags$h2(id = "charts-heading", class = "sr-only", "Charts"),
    fluidRow(
      column(12, uiOutput("status"), uiOutput("plots_ui"))
    )
  )
)

server <- function(input, output, session) {
  # The URL query string is a reactive value; it is read once, when the session starts, so isolate() makes that legal here
  query <- isolate(parseQueryString(session$clientData$url_search))
  context <- viewer_context(query)
  dataset_id <- context$dataset_id
  dir <- dataset_dir(dataset_id)
  cells_file <- if (is.null(dir)) NULL else file.path(dir, "cells.parquet")
  ready <- !is.null(cells_file) && file.exists(cells_file)

  # Plots the dataset offers (signed)
  offered <- context$plots
  # Whether the viewer may save the charts as images (DOWNLOAD access or above, signed): without it there are no buttons and no handlers
  can_download <- isTRUE(context$can_download)

  # One in-memory DuckDB per session (cheap), closed with it; the Parquet files are only read
  con <- dbConnect(duckdb())
  for (statement in duckdb_settings()) {
    dbExecute(con, statement)
  }
  session$onSessionEnded(function() dbDisconnect(con, shutdown = TRUE))
  cells_sql <- function(select = "*") {
    sprintf("SELECT %s FROM read_parquet(%s)", select, dbQuoteString(con, cells_file))
  }
  genes_file <- if (is.null(dir)) NULL else file.path(dir, "genes.parquet")
  expression_file <- if (is.null(dir)) NULL else file.path(dir, "expression.parquet")
  has_genes <- ready && file.exists(genes_file) && file.exists(expression_file)
  # The level order of the object's factor columns; datasets processed before it was written lack the file
  levels_file <- if (is.null(dir)) NULL else file.path(dir, "column_levels.parquet")
  levels_table <- if (ready && file.exists(levels_file)) {
    dbGetQuery(con, sprintf("SELECT * FROM read_parquet(%s)", dbQuoteString(con, levels_file)))
  } else {
    NULL
  }
  level_order <- function(column, values) ordered_levels(levels_table, column, values)

  # The object's scale.data (what DoHeatmap draws), for the genes it has; datasets processed before it was written lack the file
  scale_file <- if (is.null(dir)) NULL else file.path(dir, "scale_data.parquet")
  has_scaled <- has_genes && file.exists(scale_file)

  # Gene names for the picker, variable features first so they are the first suggestions
  gene_names <- reactive({
    req(has_genes)
    dbGetQuery(con, sprintf("SELECT gene FROM read_parquet(%s) ORDER BY is_variable DESC, gene_idx", dbQuoteString(con, genes_file)))$gene
  })

  # What to show for each gene: the genes file's display_name column when it has one (and the row has a value), else the gene itself.
  # Genes stay identified by their gene name everywhere else; only the picker and the plots' labels use these
  gene_display <- if (has_genes) {
    cols <- dbGetQuery(con, sprintf("SELECT * FROM read_parquet(%s) LIMIT 0", dbQuoteString(con, genes_file)))
    if ("display_name" %in% names(cols)) {
      g <- dbGetQuery(con, sprintf("SELECT gene, display_name FROM read_parquet(%s)", dbQuoteString(con, genes_file)))
      shown <- as.character(g$display_name)
      shown[is.na(shown) | !nzchar(trimws(shown))] <- g$gene[is.na(shown) | !nzchar(trimws(shown))]
      setNames(shown, g$gene)
    }
  }
  display_names <- function(genes) {
    if (length(genes) == 0) {
      return(character())
    }
    if (is.null(gene_display)) as.character(genes) else unname(ifelse(is.na(gene_display[genes]), genes, gene_display[genes]))
  }

  # Expression of the genes for every cell as a cells x genes matrix (0 where the sparse file has no entry), in cells.parquet row order
  expression_matrix <- function(genes, n_cells) {
    found <- dbGetQuery(
      con,
      sprintf(
        "SELECT gene_idx, gene FROM read_parquet(%s) WHERE gene IN (%s)",
        dbQuoteString(con, genes_file),
        paste(dbQuoteString(con, genes), collapse = ", ")
      )
    )
    m <- matrix(0, nrow = n_cells, ncol = length(genes), dimnames = list(NULL, genes))
    if (nrow(found) > 0) {
      nz <- dbGetQuery(
        con,
        sprintf(
          "SELECT gene_idx, cell_idx, value FROM read_parquet(%s) WHERE gene_idx IN (%s)",
          dbQuoteString(con, expression_file),
          paste(found$gene_idx, collapse = ", ")
        )
      )
      m[cbind(nz$cell_idx + 1, match(found$gene, genes)[match(nz$gene_idx, found$gene_idx)])] <- nz$value
    }
    m
  }

  column_info <- reactive({
    req(ready)
    dbGetQuery(con, paste("DESCRIBE", cells_sql()))
  })
  # Scaled values of the genes for every cell as a cells x genes matrix, in cells.parquet row order; NA where the object has none (a gene
  # that is not in scale.data, or a cell it was not computed for)
  scaled_matrix <- function(genes, n_cells) {
    m <- matrix(NA_real_, nrow = n_cells, ncol = length(genes), dimnames = list(NULL, genes))
    found <- dbGetQuery(
      con,
      sprintf(
        "SELECT gene_idx, gene FROM read_parquet(%s) WHERE gene IN (%s)",
        dbQuoteString(con, genes_file),
        paste(dbQuoteString(con, genes), collapse = ", ")
      )
    )
    if (nrow(found) > 0) {
      sc <- dbGetQuery(
        con,
        sprintf(
          "SELECT gene_idx, cell_idx, value FROM read_parquet(%s) WHERE gene_idx IN (%s)",
          dbQuoteString(con, scale_file),
          paste(found$gene_idx, collapse = ", ")
        )
      )
      m[cbind(sc$cell_idx + 1, match(found$gene, genes)[match(sc$gene_idx, found$gene_idx)])] <- sc$value
    }
    m
  }

  columns <- reactive(column_info()$column_name)

  # The column that labels the cells (see ANNOTATION_COL); NA when the data has neither column, then nothing can be drawn
  label_col <- reactive(c(intersect(c(ANNOTATION_COL, CLUSTER_COL), columns()), NA_character_)[[1]])
  has_clusters <- reactive(ready && !is.na(label_col()))

  # Metadata columns the UMAP and PCA can be grouped or split by: text, logical and cluster columns with at most MAX_GROUPS values,
  # and how many values each has
  group_counts <- reactive({
    info <- column_info()
    cols <- setdiff(info$column_name, c("barcode", grep(COORD_RE, info$column_name, value = TRUE)))
    cols <- cols[info$column_type[match(cols, info$column_name)] %in% c("VARCHAR", "BOOLEAN") | cols %in% c(CLUSTER_COL, label_col())]
    if (length(cols) == 0) {
      return(integer())
    }
    q <- dbQuoteIdentifier(con, cols)
    counts <- unlist(dbGetQuery(con, cells_sql(paste0("COUNT(DISTINCT ", q, ") AS c", seq_along(cols), collapse = ", "))))
    names(counts) <- cols
    counts[counts <= MAX_GROUPS | names(counts) %in% label_col()]
  })

  # The dot plot's axes from what was picked: x is one value (a column, or the genes); y is one or more columns, or the genes alone. A column
  # is on one axis only, the genes on one axis only, and an empty axis is the default (genes on x, the cell labels on y)
  dot_axes <- function(x, y) {
    cols <- names(group_counts())
    x <- if (length(x) == 1 && x %in% c(GENE_AXIS, cols)) x else GENE_AXIS
    y <- intersect(y, c(GENE_AXIS, cols))
    if (x == GENE_AXIS) {
      y <- setdiff(y, GENE_AXIS)
      if (length(y) == 0) y <- label_col()
    } else if (GENE_AXIS %in% y) {
      y <- GENE_AXIS
    } else {
      y <- setdiff(y, x)
      if (length(y) == 0) y <- setdiff(c(label_col(), cols), x)[[1]]
    }
    list(
      x = x,
      y = y,
      gene_axis = if (x == GENE_AXIS) {
        "x"
      } else if (identical(y, GENE_AXIS)) {
        "y"
      } else {
        "none"
      }
    )
  }
  # One label per combination of the values in the columns `cols` (vals: a vector per column, the same length), joined by DOT_JOIN
  dot_keys <- function(vals) if (length(vals) == 1) as.character(vals[[1]]) else do.call(paste, c(unname(vals), sep = DOT_JOIN))
  # The combinations that occur, ordered by the level order of the first column, then the second, and so on
  dot_key_levels <- function(cols, vals) {
    key <- dot_keys(vals)
    first <- !duplicated(key)
    ranks <- lapply(seq_along(cols), function(k) match(vals[[k]][first], level_order(cols[[k]], vals[[k]])))
    key[first][do.call(order, unname(ranks))]
  }

  # The tissue map of the dataset (read once per session); the tissue plot needs it, so it is not offered without one
  tissue_path <- TISSUE_PLOT_file(dataset_id)
  TISSUE_PLOT <- if (is.null(tissue_path)) NULL else read_TISSUE_PLOT(tissue_path)

  # Plots to choose from: what the dataset offers (all of them when there is no offered list, which only happens with SHINY_DEV)
  available_plots <- if (length(offered) > 0) SUPPORTED_PLOTS[SUPPORTED_PLOTS %in% offered] else SUPPORTED_PLOTS
  if (is.null(TISSUE_PLOT)) {
    available_plots <- setdiff(available_plots, "TissuePlot")
  }

  output$plot_picker <- renderUI({
    if (!ready) {
      return(NULL)
    }
    selectizeInput(
      "plots",
      "Pick your plots",
      choices = available_plots,
      selected = default_plots,
      multiple = TRUE,
      options = list(placeholder = "UMAP", plugins = list("remove_button", "clear_button"))
    )
  })

  # Like Seurat's group.by / split.by for DimPlot: group colors the cells by a column, split draws one panel per value of a column
  # Group by matters for the UMAP, PCA and heatmap, split by only for the UMAP, PCA and violin plot, so each shows while one of its plots is in the plot
  # picker (an empty picker means the default plots). The panel is only hidden, not removed, so a choice made earlier is still there when
  # it comes back.
  plot_condition <- function(plots) {
    default_shown <- tolower(any(plots %in% default_plots))
    has <- paste(sprintf("input.plots.indexOf('%s') >= 0", plots), collapse = " || ")
    sprintf("(!input.plots || input.plots.length == 0) ? %s : (%s)", default_shown, has)
  }

  group_choices <- reactive(if (has_clusters()) names(group_counts()) else character())
  output$group_picker <- renderUI({
    if (length(group_choices()) == 0) {
      return(NULL)
    }
    conditionalPanel(
      plot_condition(c("UMAP", "PCA", "Heatmap")),
      selectizeInput(
        "group_by",
        "Group by (UMAP, PCA, Heatmap)",
        choices = group_choices(),
        selected = label_col(),
        multiple = TRUE,
        width = "100%",
        options = list(plugins = list("remove_button", "clear_button"))
      )
    )
  })
  output$split_picker <- renderUI({
    if (length(group_choices()) == 0) {
      return(NULL)
    }
    # One column at a time (picking another swaps it); the x that shows on hover, or "None", goes back to no split
    conditionalPanel(
      plot_condition(c("UMAP", "PCA", "ViolinPlot")),
      selectizeInput(
        "split_by",
        "Split by (UMAP, PCA, Violin)",
        choices = c("None" = "", group_choices()),
        selected = "",
        width = "100%",
        options = list(plugins = list("clear_button"))
      )
    )
  })

  # Which values of the split by column get a panel, and in what order (drag the entries); empty is all of them in the object's order.
  # Like the dot plot's row and column filters, the values are offered as soon as a column is picked and only applied at Update plots.
  output$split_order_picker <- renderUI({
    if (length(group_choices()) == 0) {
      return(NULL)
    }
    conditionalPanel(
      sprintf("(%s) && input.split_by", plot_condition(c("UMAP", "PCA", "ViolinPlot"))),
      selectizeInput(
        "split_order",
        "Show only these split values, in this order (UMAP, PCA, Violin)",
        choices = NULL,
        multiple = TRUE,
        width = "100%",
        options = list(placeholder = "All values", plugins = list("drag_drop", "remove_button", "clear_button"))
      )
    )
  })
  observe({
    split <- input$split_by %||% ""
    req(has_clusters(), nzchar(split), split %in% names(group_counts()))
    v <- dbGetQuery(con, cells_sql(paste("DISTINCT", dbQuoteIdentifier(con, split), "AS v")))$v
    lv <- level_order(split, v[!is.na(v)])
    updateSelectizeInput(session, "split_order", choices = lv, selected = intersect(isolate(input$split_order), lv), server = TRUE)
  })

  # The dot plot's own options in place of group by and split by: what goes on each axis (a metadata column, or the genes), whether each
  # gene gets its own graph, whether the graphs share one color scale, and which rows and columns to show. They are only hidden, like the
  # others, so a choice made earlier is still there when the dot plot comes back.
  gene_on_axis_js <- sprintf("input.dot_x == '%s' || (input.dot_y && input.dot_y.indexOf('%s') >= 0)", GENE_AXIS, GENE_AXIS)
  y_is_gene_js <- sprintf("(input.dot_y && input.dot_y.indexOf('%s') >= 0)", GENE_AXIS)
  dot_condition <- function(extra) sprintf("(%s) && (%s)", plot_condition("DotPlot"), extra)
  output$dot_options <- renderUI({
    if (!has_genes || length(group_choices()) == 0) {
      return(NULL)
    }
    cols <- group_choices()
    tagList(
      conditionalPanel(
        plot_condition("DotPlot"),
        selectizeInput(
          "dot_x",
          "X axis (Dot)",
          choices = c(Gene = GENE_AXIS, setNames(setdiff(cols, label_col()), setdiff(cols, label_col()))),
          selected = GENE_AXIS,
          width = "100%"
        )
      ),
      conditionalPanel(
        plot_condition("DotPlot"),
        selectizeInput(
          "dot_y",
          "Y axis (Dot)",
          choices = cols,
          selected = label_col(),
          multiple = TRUE,
          width = "100%",
          options = list(plugins = list("remove_button"))
        )
      ),
      conditionalPanel(
        dot_condition(sprintf("input.dot_x != '%s'", GENE_AXIS)),
        selectizeInput(
          "dot_filter_x",
          "Show only these columns, in this order (Dot)",
          choices = NULL,
          multiple = TRUE,
          width = "100%",
          options = list(placeholder = "All columns", plugins = list("drag_drop", "remove_button", "clear_button"))
        )
      ),
      conditionalPanel(
        dot_condition(sprintf("!%s", y_is_gene_js)),
        selectizeInput(
          "dot_filter_y",
          "Show only these rows, in this order (Dot)",
          choices = NULL,
          multiple = TRUE,
          width = "100%",
          options = list(placeholder = "All rows", plugins = list("drag_drop", "remove_button", "clear_button"))
        )
      ),
      conditionalPanel(
        dot_condition(gene_on_axis_js),
        div(class = "accent", style = "margin-top: 25px", checkboxInput("dot_per_gene", "Each gene on its own graph (Dot)", value = FALSE))
      ),
      conditionalPanel(
        dot_condition(sprintf("input.gene && input.gene.length > 1 && (!(%s) || input.dot_per_gene)", gene_on_axis_js)),
        radioButtons(
          "dot_scale",
          "Color scale (Dot)",
          choices = c("Per graph" = "graph", "Shared by all graphs" = "global"),
          selected = "graph",
          inline = TRUE
        )
      )
    )
  })

  # What each axis may hold: the genes only on their own, and no column on both axes. The choices follow the other axis right away (the
  # chart only changes at Update plots). An axis whose value is no longer allowed falls back to the first one that is.
  observe({
    req(has_genes, length(group_choices()) > 0, !is.null(input$dot_x))
    cols <- group_choices()
    ys <- input$dot_y %||% character()
    x_choices <- function(ys) if (GENE_AXIS %in% ys) cols else c(GENE_AXIS, setdiff(cols, ys))
    x <- input$dot_x
    if (!x %in% x_choices(ys)) {
      x <- x_choices(ys)[[1]]
    }
    y_choices <- if (x == GENE_AXIS) {
      cols
    } else if (GENE_AXIS %in% ys) {
      GENE_AXIS
    } else if (length(ys) == 0) {
      c(GENE_AXIS, setdiff(cols, x))
    } else {
      setdiff(cols, x)
    }
    ys <- intersect(ys, y_choices)
    named <- function(v) setNames(v, ifelse(v == GENE_AXIS, "Gene", v))
    updateSelectizeInput(session, "dot_x", choices = named(x_choices(ys)), selected = x)
    updateSelectizeInput(session, "dot_y", choices = named(y_choices), selected = ys)
  })

  # The rows and columns the filters offer: the values (or combinations of values, for several y columns) the cells have in the columns on
  # the axes, in the order of the object's levels
  observe({
    plots <- if (length(input$plots)) input$plots else default_plots
    req(has_genes, has_clusters(), "DotPlot" %in% plots, !is.null(input$dot_x))
    ax <- dot_axes(input$dot_x, input$dot_y)
    offer <- function(id, cols) {
      df <- dbGetQuery(con, cells_sql(paste("DISTINCT", paste(dbQuoteIdentifier(con, cols), collapse = ", "))))
      lv <- dot_key_levels(cols, lapply(df, as.character))
      updateSelectizeInput(session, id, choices = lv, selected = intersect(isolate(input[[id]]), lv), server = TRUE)
    }
    if (ax$gene_axis != "y") {
      offer("dot_filter_y", ax$y)
    }
    if (ax$x != GENE_AXIS) offer("dot_filter_x", ax$x)
  })

  # Label clusters writes the group names on the cells, so only the UMAP and PCA have it
  output$label_option <- renderUI({
    conditionalPanel(
      plot_condition(c("UMAP", "PCA")),
      div(class = "accent", style = "margin-top: 25px", checkboxInput("label", "Label clusters (UMAP, PCA)", value = TRUE))
    )
  })

  # scCustomize's na_cutoff: cells expressing a picked gene at or below it are drawn grey under the others (UMAP and PCA only); empty (NA) is no cutoff
  output$na_cutoff_picker <- renderUI({
    if (!has_genes) {
      return(NULL)
    }
    conditionalPanel(
      plot_condition(c("UMAP", "PCA")),
      div(
        class = "accent",
        numericInput(
          "na_cutoff",
          "Grey out expression at or below (UMAP, PCA)",
          value = NA,
          min = 0,
          step = 0.1,
          width = "100%"
        )
      )
    )
  })
  output$violin_options <- renderUI({
    if (!has_genes) {
      return(NULL)
    }
    conditionalPanel(
      plot_condition("ViolinPlot"),
      div(
        class = "accent",
        style = "margin-top: 25px",
        checkboxInput("violin_median", "Show median (Violin)", value = FALSE),
        checkboxInput("violin_box", "Show boxplot (Violin)", value = FALSE)
      )
    )
  })

  # Server-side selectize: the browser only receives the matches for what is typed, which matters with tens of thousands of genes
  output$gene_picker <- renderUI({
    if (!has_genes) {
      return(NULL)
    }
    selectizeInput(
      "gene",
      "Pick your genes",
      choices = NULL,
      multiple = TRUE,
      options = list(
        placeholder = "Search genes",
        maxOptions = 50,
        plugins = list("remove_button", "clear_button"),
        # Server-side options load asynchronously, so once a search comes back empty, open the dropdown with a message
        onLoad = I(
          "function(data) {
          var q = (this.lastValue || '').trim();
          if (q && !this.search(q).items.length) {
            this.$dropdown_content.html('<div class=\"no-results\" style=\"padding: 5px 8px;\">Gene not found</div>');
            this.$dropdown.css('width', this.$control.outerWidth()).show();
          }
        }"
        )
      )
    )
  })
  observe({
    req(has_genes)
    genes <- gene_names()
    updateSelectizeInput(session, "gene", choices = setNames(genes, display_names(genes)), server = TRUE)
  })

  # ---- gene groups (UMAP, PCA): a name and pasted genes each, added and removed with buttons ----------------------------------------
  output$gene_group_section <- renderUI({
    if (!has_genes) {
      return(NULL)
    }
    div(
      class = "accent",
      tags$label("Gene groups: the mean and median expression of the genes in a group, a pair of panels or rows per group"),
      div(id = "gene_groups"),
      actionButton("add_group", "Add group", class = "btn-default btn-sm")
    )
  })
  gene_group_ids <- reactiveVal(integer())
  group_counter <- 0L
  observeEvent(input$add_group, {
    if (length(gene_group_ids()) >= MAX_GENE_GROUPS) {
      showNotification(sprintf("At most %d groups.", MAX_GENE_GROUPS), type = "warning")
      return()
    }
    group_counter <<- group_counter + 1L
    k <- group_counter
    gene_group_ids(c(gene_group_ids(), k))
    insertUI(
      "#gene_groups",
      where = "beforeEnd",
      ui = div(
        id = paste0("group_box_", k),
        style = "display: flex; gap: 8px; align-items: flex-start; margin-bottom: 6px;",
        div(style = "flex: 1;", textInput(paste0("group_name_", k), NULL, placeholder = "Group name", width = "100%")),
        div(
          style = "flex: 3;",
          textAreaInput(
            paste0("group_genes_", k),
            NULL,
            placeholder = "Paste genes: comma, space or line separated",
            rows = 2,
            width = "100%"
          ),
          uiOutput(paste0("group_missing_", k))
        ),
        actionButton(paste0("group_remove_", k), "Remove", class = "btn-default btn-sm", `aria-label` = "Remove this group")
      )
    )
    output[[paste0("group_missing_", k)]] <- renderUI({
      parsed <- parse_gene_list(input[[paste0("group_genes_", k)]] %||% "", gene_names())
      if (length(parsed$missing)) {
        tags$small(class = "text-muted", "Not found: ", paste(head(parsed$missing, 10), collapse = ", "), if (length(parsed$missing) > 10) ", ...")
      }
    })
    observeEvent(
      input[[paste0("group_remove_", k)]],
      {
        removeUI(paste0("#group_box_", k))
        gene_group_ids(setdiff(gene_group_ids(), k))
      },
      once = TRUE,
      ignoreInit = TRUE
    )
  })
  # The groups as of the press of Update plots: name, label for the panel, and the genes the dataset has (groups without any are dropped)
  read_gene_groups <- function() {
    if (!has_genes) {
      return(list())
    }
    known <- gene_names()
    groups <- list()
    for (k in gene_group_ids()) {
      genes <- parse_gene_list(input[[paste0("group_genes_", k)]] %||% "", known)$genes
      if (length(genes) == 0) {
        next
      }
      name <- trimws(input[[paste0("group_name_", k)]] %||% "")
      groups[[length(groups) + 1]] <- list(name = if (nzchar(name)) name else sprintf("Group %d", length(groups) + 1), genes = genes)
    }
    labels <- make.unique(vapply(
      groups,
      function(g) sprintf("Group: %s (%d gene%s)", g$name, length(g$genes), if (length(g$genes) == 1) "" else "s"),
      ""
    ))
    for (j in seq_along(groups)) {
      groups[[j]]$label <- labels[[j]]
    }
    groups
  }

  # Cell types are the clusters; nothing selected means all cells
  output$cell_type_picker <- renderUI({
    if (!ready) {
      return(NULL)
    }
    selectizeInput(
      "cell_types",
      "Pick your cell types",
      choices = NULL,
      multiple = TRUE,
      options = list(placeholder = "All clusters", plugins = list("remove_button", "clear_button"))
    )
  })
  all_clusters <- reactive({
    req(has_clusters())
    level_order(label_col(), dbGetQuery(con, cells_sql(paste("DISTINCT", dbQuoteIdentifier(con, label_col()), "AS v")))$v)
  })
  observe(updateSelectizeInput(session, "cell_types", choices = all_clusters()))

  # What the plots show. Read on startup (the button starts at 0, which ignoreNULL = FALSE lets through) and on every press of the
  # button, so picking genes or cell types changes nothing until then
  selection <- eventReactive(
    input$generate,
    {
      list(
        plots = input$plots,
        genes = if (has_genes) input$gene else character(),
        gene_groups = read_gene_groups(),
        cell_types = input$cell_types,
        # The checkbox is rendered by renderUI, so on the first draw it does not exist yet (NULL): that counts as its default, on
        label = isTRUE(input$label %||% TRUE),
        group_by = input$group_by,
        split_by = input$split_by %||% "",
        split_order = input$split_order,
        dot_x = input$dot_x,
        dot_y = input$dot_y,
        dot_per_gene = isTRUE(input$dot_per_gene),
        dot_scale = input$dot_scale %||% "graph",
        dot_filter_x = input$dot_filter_x,
        dot_filter_y = input$dot_filter_y,
        na_cutoff = input$na_cutoff %||% NA_real_,
        violin_median = isTRUE(input$violin_median),
        violin_box = isTRUE(input$violin_box)
      )
    },
    ignoreNULL = FALSE
  )

  # The plot shown first: the UMAP, or the first plot the dataset offers when it does not offer that
  default_plots <- if ("UMAP" %in% available_plots) "UMAP" else head(available_plots, 1)

  # The plots on screen follow the picker as of the last press of the button; picking none falls back to the defaults
  shown <- reactive({
    chosen <- selection()$plots
    if (length(chosen) == 0) default_plots else SUPPORTED_PLOTS[SUPPORTED_PLOTS %in% chosen]
  })

  # A split by column, the violin or heat plot, or a dot plot with columns of dots makes the charts wide, so picking one sets the chart width to its maximum, and
  # going back to none sets the default; the width can still be changed afterwards. An empty plot picker means the defaults.
  observe({
    plots <- if (length(input$plots)) input$plots else default_plots
    # The dot plot is only narrow with one gene per graph and the genes on x, which leaves a single column of dots
    shared_dot <- identical(input$dot_scale, "global") && length(input$gene) > 1
    narrow_dot <- tryCatch(
      dot_axes(input$dot_x, input$dot_y)$x == GENE_AXIS && isTRUE(input$dot_per_gene) && !shared_dot,
      error = function(e) FALSE
    )
    wide <- nzchar(input$split_by %||% "") || any(c("ViolinPlot", "Heatmap") %in% plots) || ("DotPlot" %in% plots && !narrow_dot)
    updateNumericInput(session, "chart_size", value = if (wide) MAX_CHART_WIDTH else 600)
  })

  # What was typed, kept between the limits (an empty or invalid box is the default); debounced so typing does not redraw on every digit
  chart_size <- debounce(
    reactive({
      width <- suppressWarnings(as.integer(input$chart_size %||% 600))
      if (is.na(width)) 600L else as.integer(min(max(width, MIN_CHART_WIDTH), MAX_CHART_WIDTH))
    }),
    300
  )

  # The row under a chart: a (?) that says what the plot is (on hover and keyboard focus), a link to its documentation and, only for
  # viewers with DOWNLOAD access or above, the Save as buttons
  download_buttons <- function(id, title) {
    kind <- sub("^plot_", "", sub("_[0-9]+$", "", id))
    help_text <- unname(PLOT_HELP[kind])
    tip_id <- paste0("help-", id)
    div(
      style = "display: flex; gap: 10px; align-items: center; margin-top: 4px; flex-wrap: wrap;",
      tags$a(
        href = paste0(HELP_URL, "#", tolower(kind)),
        target = "_blank",
        rel = "noopener noreferrer",
        style = "font-size: 12px;",
        `aria-label` = paste("Help for the", title, "(opens in a new tab)"),
        "Help"
      ),
      if (!is.na(help_text)) {
        span(
          class = "chart-help",
          tags$button(
            type = "button",
            class = "chart-help-icon",
            `aria-label` = paste("What the", title, "shows"),
            `aria-describedby` = tip_id,
            decorative_icon("circle-question")
          ),
          span(id = tip_id, class = "chart-help-tip", role = "tooltip", help_text)
        )
      },
      if (can_download) {
        div(
          class = "chart-downloads",
          role = "group",
          `aria-label` = paste("Save the", title, "as an image"),
          style = "display: flex; gap: 6px; align-items: center;",
          span("Save as", style = "font-size: 12px;"),
          lapply(names(DOWNLOAD_FORMATS), function(ext) {
            downloadButton(
              paste0("download_", id, "_", ext),
              DOWNLOAD_FORMATS[[ext]],
              class = "btn-sm btn-default",
              icon = decorative_icon("download")
            )
          })
        )
      }
    )
  }

  # The name of a chart: its heading for screen readers and part of the label of its Save as buttons. With several group by charts, the
  # column each is colored by tells them apart
  chart_title <- function(id) {
    i <- suppressWarnings(as.integer(sub("^.*_", "", id)))
    kind <- sub("^plot_", "", sub("_[0-9]+$", "", id))
    switch(
      kind,
      UMAP = ,
      PCA = if (n_group_plots() > 1) sprintf("%s colored by %s", kind, group_cols()[[i]]) else kind,
      Heatmap = if (n_heatmaps() > 1) sprintf("Heatmap grouped by %s", group_cols()[[i]]) else "Heatmap",
      ViolinPlot = "Violin plot",
      DotPlot = if (n_dot_graphs() > 1) sprintf("Dot plot of %s", item_names()[[i]]) else "Dot plot",
      TissuePlot = "Tissue plot",
      TissueCells = "Tissue map with cell types",
      id
    )
  }

  output$plots_ui <- renderUI({
    # Every chart is a box of the chart width (never wider than the page), flowing left to right and wrapping, so small charts sit
    # side by side. The width is not held back by Update plots; it is debounced so typing it does not redraw on every digit.
    size <- chart_size()
    # The UMAP and PCA with genes hold the reference and a panel per gene, so they get a fixed width of GENE_CHART_WIDTH
    gene_size <- GENE_CHART_WIDTH
    ids <- unlist(lapply(shown(), function(p) {
      if (p %in% c("UMAP", "PCA")) {
        paste0("plot_", p, "_", seq_len(n_group_plots()))
      } else if (p == "Heatmap") {
        paste0("plot_Heatmap_", seq_len(n_heatmaps()))
      } else if (p == "DotPlot") {
        paste0("plot_DotPlot_", seq_len(n_dot_graphs()))
      } else if (p == "TissuePlot" && n_items() > 0) {
        c("plot_TissueCells", "plot_TissuePlot")
      } else {
        paste0("plot_", p)
      }
    }))
    div(
      style = "display: flex; flex-wrap: wrap; gap: 16px; align-items: flex-start;",
      lapply(ids, function(id) {
        if (id %in% c("plot_TissuePlot", "plot_TissueCells")) {
          # Hovering an outline shows its numbers (tissue_tip / tissue_cells_tip), placed relative to the chart
          hover_id <- if (id == "plot_TissuePlot") "tissue_hover" else "tissue_cells_hover"
          div(
            style = sprintf("width: %dpx; max-width: 100%%; position: relative;", size),
            tags$h3(class = "sr-only", chart_title(id)),
            plotOutput(id, width = "100%", height = "auto", hover = hoverOpts(hover_id, delay = 80, delayType = "debounce")),
            uiOutput(if (id == "plot_TissuePlot") "tissue_tip" else "tissue_cells_tip"),
            # The numbers the hover shows, for keyboard and screen reader users (a native <details>, so it opens with Enter or Space)
            if (id == "plot_TissuePlot") tags$details(tags$summary("Show the values as a table"), tableOutput("tissue_values")),
            download_buttons(id, chart_title(id))
          )
        } else {
          div(
            style = sprintf(
              "width: %dpx; max-width: 100%%;",
              if (n_items() > 0 && grepl("^plot_(UMAP|PCA)_", id)) {
                gene_size
              } else if (grepl("^plot_DotPlot_", id)) {
                tryCatch(dot_box_width(size), error = function(e) size)
              } else {
                size
              }
            ),
            tags$h3(class = "sr-only", chart_title(id)),
            plotOutput(id, width = "100%", height = "auto"),
            download_buttons(id, chart_title(id))
          )
        }
      })
    )
  })

  # What a screen reader says after Update plots: which plots are now shown (a count tells one press from the next, so the same message is
  # read again), and why the plots that need genes are empty when none are picked
  output$update_status <- renderText({
    req(input$generate > 0)
    plots <- shown()
    msg <- sprintf("Plots updated (%d): %s.", input$generate, paste(plots, collapse = ", "))
    needs_genes <- intersect(plots, c("ViolinPlot", "DotPlot", "Heatmap"))
    if (n_items() == 0 && length(needs_genes) > 0) {
      msg <- paste0(
        msg,
        " ",
        paste(needs_genes, collapse = ", "),
        if (length(needs_genes) == 1) " needs" else " need",
        " at least one gene or gene group: pick one, then press Update plots."
      )
    }
    msg
  })

  output$status <- renderUI({
    if (is.null(context)) {
      tags$div(class = "alert alert-danger", role = "alert", "This viewer link is missing, invalid or has expired. Reload the dataset page.")
    } else if (!ready) {
      tags$div(class = "alert alert-warning", role = "status", "Parquet data not found (dataset not processed yet).")
    } else if (!has_clusters()) {
      tags$div(
        class = "alert alert-warning",
        role = "status",
        paste("This dataset has no", ANNOTATION_COL, "or", CLUSTER_COL, "column to color the plot by.")
      )
    } else if ("TissuePlot" %in% offered && is.null(TISSUE_PLOT)) {
      tags$div(
        class = "alert alert-info",
        role = "status",
        "The tissue plot is not available: this dataset has no readable tissue map (a CSV of a ggPlantmap table, with the columns ROI.name, ROI.id, x and y)."
      )
    }
  })

  # Columns the UMAP and PCA are colored by, one chart each (Seurat's group.by with several columns); none picked means the cell labels
  group_cols <- reactive({
    req(has_clusters())
    group <- intersect(selection()$group_by, names(group_counts()))
    if (length(group) == 0) label_col() else head(group, MAX_GROUP_PLOTS)
  })
  # The heatmap needs genes, so unlike the UMAP and PCA it is drawn once per group by column even when genes are picked
  n_heatmaps <- reactive(if (!has_clusters()) 1 else length(group_cols()))
  # Genes color the cells by expression, so group by does not apply and one chart is enough
  n_group_plots <- reactive(if (!has_clusters() || length(selection()$genes) + length(selection()$gene_groups) > 0) 1 else length(group_cols()))

  # ---- data shared by the plots (computed once per press of the button) ------------------------------------------------------------
  # Coordinates and cluster of the cells that pass the cell type filter, plus their expression of the picked genes (cells x genes)
  plot_data <- reactive({
    req(has_clusters())
    sel <- selection()
    pcs <- intersect(c("pca_1", "pca_2"), columns())
    # Group and split only count when they name a column we offered (the picker can be stale after a reload)
    group <- group_cols()
    split <- if (isTRUE(sel$split_by %in% names(group_counts()))) sel$split_by else NULL
    # The dot plot's axis columns, as dot1, dot2, ...
    dcols <- if ("DotPlot" %in% shown()) dot_spec()$cols else character()
    q <- function(col, as) paste(dbQuoteIdentifier(con, col), "AS", as)
    cells <- dbGetQuery(
      con,
      cells_sql(paste(
        c(
          "umap_1",
          "umap_2",
          pcs,
          q(label_col(), "cluster"),
          q(group, paste0("grp", seq_along(group))),
          if (!is.null(split)) q(split, "spl"),
          if (length(dcols)) q(dcols, paste0("dot", seq_along(dcols)))
        ),
        collapse = ", "
      ))
    )
    cells$cluster <- as.character(cells$cluster)
    for (k in paste0("grp", seq_along(group))) {
      cells[[k]] <- as.character(cells[[k]])
    }
    if (!is.null(split)) {
      cells$spl <- as.character(cells$spl)
    }
    for (k in seq_along(dcols)) {
      cells[[paste0("dot", k)]] <- as.character(cells[[paste0("dot", k)]])
    }
    selected <- if (length(sel$cell_types)) cells$cluster %in% sel$cell_types else rep(TRUE, nrow(cells))
    keep <- selected
    shiny::validate(shiny::need(any(keep), "No cells match the selection")) # jsonlite also exports validate()
    group_genes <- lapply(sel$gene_groups, `[[`, "genes")
    all_genes <- unique(c(sel$genes, unlist(group_genes)))
    full <- if (length(all_genes) > 0) expression_matrix(all_genes, nrow(cells))[keep, , drop = FALSE] else NULL
    expr <- if (length(sel$genes) > 0) full[, sel$genes, drop = FALSE] else NULL
    # The single genes go by their display names from here on (made unique should two genes share one)
    gene_ids <- sel$genes
    if (length(gene_ids) > 0) {
      colnames(expr) <- make.unique(display_names(gene_ids))
    }
    # Every plot draws the same items: each group's mean and median scores first, then the single genes, as if they were genes
    scores <- if (length(group_genes)) group_scores(full, setNames(group_genes, vapply(sel$gene_groups, `[[`, "", "label")))
    if (length(group_genes) > 0) {
      expr <- cbind(scores, expr)
    }
    n_total <- nrow(cells)
    # The UMAP and PCA also draw the cells of the other cell types, in grey (as cells that do not express the gene, when genes are picked)
    background <- cells[!selected, , drop = FALSE]
    cells <- cells[keep, , drop = FALSE]
    list(
      n_total = n_total,
      keep_idx = which(keep),
      background = background,
      na_cutoff = sel$na_cutoff,
      cells = cells,
      expr = expr,
      genes = colnames(expr),
      gene_ids = c(rep(NA_character_, if (is.null(scores)) 0L else ncol(scores)), gene_ids),
      gene_groups = sel$gene_groups,
      n_group_items = if (is.null(scores)) 0L else ncol(scores),
      clusters = level_order(label_col(), cells$cluster),
      label = sel$label,
      group_cols = group,
      splits = if (!is.null(split)) pick_splits(sel$split_order, level_order(split, cells$spl)),
      scatter_splits = if (!is.null(split)) pick_splits(sel$split_order, level_order(split, c(cells$spl, background$spl)))
    )
  })

  # The split values to draw: the ones picked in the split order control, in its order, or all of them (in the object's order) when none is
  # picked. A picked value no cell has is left out.
  pick_splits <- function(picked, all) if (length(picked)) intersect(picked, all) else all

  # One row per cell and gene, for the plots that need expression; asks for genes when none were picked
  long_expression <- function(d) {
    shiny::validate(shiny::need(length(d$genes) > 0, "Pick at least one gene or gene group, then press Update plots."))
    df <- data.frame(
      cluster = factor(rep(d$cells$cluster, times = length(d$genes)), levels = d$clusters),
      gene = factor(rep(d$genes, each = nrow(d$cells)), levels = d$genes),
      value = as.vector(d$expr)
    )
    if (!is.null(d$splits)) {
      df$spl <- factor(rep(d$cells$spl, times = length(d$genes)), levels = d$splits)
      df <- df[!is.na(df$spl), , drop = FALSE] # cells of the split values that were not picked
    }
    df
  }

  # Width of a plot's box as the browser laid it out, for heights that follow it
  plot_width <- function(id) session$clientData[[paste0("output_", id, "_width")]] %||% 800

  # What a screen reader says for a chart (the alt text of its image): the kind of chart, the cells and genes in it and what the colors mean.
  # Each description follows the selection as of the last press of Update plots, like the chart itself
  chart_description <- function(kind, i = 1) {
    d <- plot_data()
    genes <- d$genes
    cells <- sprintf("%s cells", format(nrow(d$cells), big.mark = ","))
    split_text <- if (!is.null(d$splits)) sprintf(" One panel per value of %s (%s).", selection()$split_by, list_text(d$splits)) else ""
    group <- if (kind %in% c("UMAP", "PCA", "Heatmap") && length(d$group_cols) >= i) d$group_cols[[i]] else NULL
    groups <- if (!is.null(group)) list_text(level_order(group, d[["cells"]][[paste0("grp", i)]])) else ""
    switch(
      kind,
      UMAP = ,
      PCA = if (length(d$genes) > 0) {
        sprintf(
          "%s scatter plot of %s, first a panel with the cells colored by %s (%s), then one panel per gene or gene group (%s). In these panels cells are colored by expression, darker is higher, on one scale for all panels; a group's panels show the mean and the median expression of its genes; cells that do not express the gene are grey.%s%s",
          kind,
          cells,
          d$group_cols[[1]],
          list_text(level_order(d$group_cols[[1]], d[["cells"]][["grp1"]])),
          list_text(d$genes),
          split_text,
          if (isTRUE(d$label)) " Each group is labeled in the first panel." else ""
        )
      } else {
        sprintf(
          "%s scatter plot of %s, colored by %s: %s.%s%s",
          kind,
          cells,
          group,
          groups,
          if (isTRUE(d$label)) " Each group is labeled on the plot." else "",
          split_text
        )
      },
      ViolinPlot = sprintf(
        "Violin plot of the expression of %s in each cluster (%s).%s",
        list_text(genes),
        list_text(d$clusters),
        split_text
      ),
      DotPlot = {
        dd <- dot_data()
        sp <- dd$spec
        gi <- if (dot_shared()) unlist(dd$graphs) else dd$graphs[[i]]
        axis_text <- function(is_gene, cols, lv) {
          if (is_gene) sprintf("genes (%s)", list_text(gi)) else sprintf("%s (%s)", paste(cols, collapse = " and "), list_text(lv))
        }
        sprintf(
          "Dot plot with %s on the x axis and %s on the y axis. Dot size is the percent of cells expressing the gene, color is the scaled average expression.%s",
          axis_text(sp$gene_axis == "x", sp$x, dd$x_levels),
          axis_text(sp$gene_axis == "y", sp$y, dd$y_levels),
          if (!sp$per_gene) {
            ""
          } else if (dot_shared()) {
            sprintf(" One graph per gene (%s), sharing one color scale.", list_text(gi))
          } else {
            sprintf(" This graph is for the gene %s.", gi)
          }
        )
      },
      Heatmap = sprintf(
        "Heatmap of the expression of %s: a column per cell, grouped by %s (%s), a row per gene.",
        list_text(genes),
        group,
        groups
      ),
      TissuePlot = if (length(genes) > 0) {
        sprintf(
          "Tissue map with one panel per gene (%s). Each tissue outline is filled with the average expression of its cell type, darker is higher; outlines that match no cell type are grey. The values are also listed in the table below the chart.",
          list_text(genes)
        )
      } else {
        sprintf("Tissue map, each outline filled with its cell type (%s); outlines that match no cell type are grey.", list_text(d$clusters))
      },
      TissueCells = sprintf(
        "Tissue map, each outline filled with its cell type (%s); outlines that match no cell type are grey.",
        list_text(d$clusters)
      )
    )
  }
  chart_alt <- function(kind, i = 1) function() tryCatch(chart_description(kind, i), error = function(e) paste(kind, "chart"))

  # The charts as they were last drawn, by output id, so a download is the very chart on screen (same data, same selection)
  drawn <- new.env()
  remember <- function(id, p) {
    drawn[[id]] <- p
    p
  }

  # Split by panel headings wrap onto several lines instead of being cut off when a value is longer than its panel is wide
  split_labeller <- labeller(spl = label_wrap_gen(width = 15))

  # Panels of about 4:3 cells, 350-700 px tall each
  grid_height <- function(id, rows, cols) {
    as.integer(rows * max(350, min(700, plot_width(id) / cols * 0.75)))
  }

  # Styled like Seurat's DimPlot / FeaturePlot: no grid, axis lines only, discrete groups in a colorblind-friendly palette, numeric values
  # on a plasma gradient (dark = high) with the highest values drawn last and cells that do not express the gene grey underneath. Above 100k cells Seurat rasterizes the points; so do we.
  # With genes there is a panel per gene (and per split value, genes down and splits across, like FeaturePlot's split.by) and group.by
  # does not apply, as in FeaturePlot; without genes the cells are colored by the group and split.by makes a panel per value.
  # One scatter chart of the plot data d: with genes a panel per gene, without them the cells colored by group i. title adds the group name
  # The groups the cells are colored by in group by chart i (one per group and split value when split), with each cell's group
  group_levels <- function(d, i) {
    grp <- d$cells[[paste0("grp", i)]]
    # One color and one legend entry per group, the same in every split panel
    list(grp = grp, lv = level_order(d$group_cols[[i]], grp))
  }

  # Where the legend of a chart colored by group goes: on the right while its keys fit in one column next to the chart, else below the
  # chart in as many columns as fit across it (a long list of groups would otherwise wrap into columns that squeeze the plot away).
  # height is what the chart needs for the legend below it
  legend_info <- function(d, i, id) {
    lv <- group_levels(d, i)$lv
    key_height <- 22
    if (length(lv) * key_height <= scatter_base_height(id) - 80) {
      return(list(bottom = FALSE, height = 0))
    }
    key_width <- 30 + 7.5 * max(nchar(lv))
    ncol <- max(1L, as.integer(floor((plot_width(id) - 20) / key_width)))
    list(bottom = TRUE, ncol = ncol, height = as.integer(ceiling(length(lv) / ncol) * key_height + 30))
  }

  scatter_panel <- function(x, y, i = 1, d = plot_data(), title = FALSE, limits = NULL, legend = NULL) {
    shiny::validate(shiny::need(all(c(x, y) %in% names(d$cells)), paste("This dataset has no", x, "/", y, "coordinates.")))
    split <- !is.null(d$splits)
    if (length(d$genes) > 0) {
      n <- length(d$genes)
      # The cells of the cell types that were not picked count as not expressing; they and the cells at or below na_cutoff (when set) are
      # NA (drawn grey) and sorted first, so the expressing cells are drawn on top of them
      shown_cells <- rbind(d$cells[c(x, y, if (split) "spl")], d$background[c(x, y, if (split) "spl")])
      expr <- rbind(d$expr, matrix(NA_real_, nrow(d$background), n))
      if (!is.na(d$na_cutoff)) {
        expr[!is.na(expr) & expr <= d$na_cutoff] <- NA
      }
      df <- data.frame(
        x = rep(shown_cells[[x]], times = n),
        y = rep(shown_cells[[y]], times = n),
        color = as.vector(expr),
        gene = factor(rep(d$genes, each = nrow(shown_cells)), levels = d$genes)
      )
      if (split) {
        df$spl <- factor(rep(shown_cells$spl, times = n), levels = d$scatter_splits)
        df <- df[!is.na(df$spl), , drop = FALSE] # cells of the split values that were not picked
      }
      df <- df[order(!is.na(df$color), df$color), ]
    } else {
      gl <- group_levels(d, i)
      grp <- gl$grp
      lv <- gl$lv
      df <- data.frame(x = d$cells[[x]], y = d$cells[[y]], color = factor(grp, levels = lv))
      if (split) {
        df$spl <- factor(d$cells$spl, levels = d$scatter_splits)
        df <- df[!is.na(df$spl), , drop = FALSE]
      }
    }
    p <- ggplot(df, aes(x, y, color = color))
    scatter_layer <- function(...) if (nrow(df) > 1e5) geom_scattermore(pointsize = 2, ...) else geom_point(size = 1, ...)
    # Without genes the cells of the cell types that were not picked are a grey layer under the colored cells
    if (length(d$genes) == 0 && nrow(d$background) > 0) {
      bg <- data.frame(x = d$background[[x]], y = d$background[[y]])
      if (split) {
        bg$spl <- factor(d$background$spl, levels = d$scatter_splits)
        bg <- bg[!is.na(bg$spl), , drop = FALSE]
      }
      p <- p + scatter_layer(data = bg, mapping = aes(x, y), color = "lightgrey", inherit.aes = FALSE)
    }
    p <- p + scatter_layer()
    p <- p + labs(x = x, y = y, color = NULL) + theme_classic(base_size = 14)
    if (length(d$genes) > 0) {
      p <- p +
        scale_color_viridis_c(option = "plasma", direction = -1, begin = 0.1, end = 0.9, na.value = "lightgrey", limits = limits) +
        labs(color = "Expression")
      if (split) p + facet_grid(gene ~ spl, labeller = split_labeller) else p + facet_wrap(~gene, ncol = ceiling(sqrt(length(d$genes))))
    } else {
      # Seurat's LabelClusters: the label sits at the median of each group's coordinates (in each panel when split)
      if (d$label) {
        centers <- aggregate(df[c("x", "y")], df[c("color", if (split) "spl")], median)
        p <- p + geom_text(data = centers, aes(label = color), color = "black", size = 5, show.legend = FALSE)
      }
      if (title || length(d$group_cols) > 1) {
        p <- p + ggtitle(d$group_cols[[i]])
      }
      p <- p +
        scale_color_manual(values = colorblind_palette(nlevels(df$color)), drop = FALSE) +
        guides(color = guide_legend(override.aes = list(size = 3), ncol = if (isTRUE(legend$bottom)) legend$ncol))
      if (isTRUE(legend$bottom)) {
        p <- p + theme(legend.position = "bottom")
      }
      if (split) p + facet_wrap(~spl, ncol = min(nlevels(df$spl), 4), labeller = split_labeller) else p
    }
  }

  # With genes picked the chart also holds the reference, the cells colored by the first group by column as without genes (Seurat's
  # DimPlot next to its FeaturePlot): one more panel before the gene panels, or a row above them when split (patchwork joins them)
  scatter_plot <- function(x, y, i = 1, id) {
    d <- plot_data()
    if (length(d$genes) == 0) {
      return(scatter_panel(x, y, i, d, legend = legend_info(d, i, id)))
    }
    legend <- legend_info(d, 1, id)
    ref_d <- d
    ref_d$genes <- character(0)
    ref <- scatter_panel(x, y, 1, ref_d, title = TRUE, legend = legend)
    if (!is.null(d$splits)) {
      # Heights in pixels: the reference row with its legend, then a row per gene
      panel <- grid_height(id, 1, length(d$splits))
      return(wrap_plots(list(ref, scatter_panel(x, y, 1, d)), ncol = 1, heights = c(panel + legend$height, panel * length(d$genes))))
    }
    # One scale for all the genes, as when they are facets of one plot
    limits <- range(d$expr, na.rm = TRUE)
    gene_panels <- lapply(seq_along(d$genes), function(k) {
      dk <- d
      dk$genes <- d$genes[[k]]
      dk$expr <- d$expr[, k, drop = FALSE]
      scatter_panel(x, y, 1, dk, limits = limits)
    })
    # guides = "collect" merges the identical color bars into one legend (the reference keeps its own)
    p <- wrap_plots(c(list(ref), gene_panels), ncol = scatter_ncol(length(gene_panels) + 1, length(d$gene_groups) > 0), guides = "collect")
    if (legend$bottom) p & theme(legend.position = "bottom") else p
  }

  # What the plots draw one panel, row or dot per: the mean and the median of each group, then the picked genes (names as in plot_data())
  item_names <- function() {
    groups <- vapply(selection()$gene_groups, `[[`, "", "label")
    # paste0 would give ", mean" for no groups at all
    if (length(groups) > 0) {
      groups <- as.vector(rbind(paste0(groups, ", mean"), paste0(groups, ", median")))
    }
    c(groups, make.unique(display_names(selection()$genes)))
  }
  n_items <- function() length(item_names())
  n_genes <- function() max(1, n_items())

  # Rows and columns of panels in the UMAP / PCA plot, mirroring the facets in scatter_plot (an upper bound when cells are filtered out)
  scatter_base_height <- function(id) {
    sel <- selection()
    splits <- if (isTRUE(sel$split_by %in% names(group_counts()))) group_counts()[[sel$split_by]] else 0
    if (splits > 0 && length(sel$split_order)) {
      splits <- min(splits, length(sel$split_order))
    }
    genes <- n_items() > 0
    # With genes the reference (colored by group) is one more panel: a row above the gene rows when split, else the first of the grid
    if (splits > 0 && genes) {
      grid_height(id, n_genes() + 1, splits)
    } else if (splits > 0) {
      cols <- min(splits, 4)
      grid_height(id, ceiling(splits / cols), cols)
    } else if (!genes) {
      grid_height(id, 1, 1)
    } else {
      cols <- scatter_ncol(n_items() + 1, length(selection()$gene_groups) > 0)
      grid_height(id, ceiling((n_items() + 1) / cols), cols)
    }
  }
  # Plus the room for a legend below the chart when the groups are many
  scatter_height <- function(id) {
    i <- suppressWarnings(as.integer(sub("^.*_", "", id)))
    legend <- tryCatch(legend_info(plot_data(), if (n_items() > 0) 1 else i, id), error = function(e) list(height = 0))
    as.integer(scatter_base_height(id) + legend$height)
  }

  # One output per group by chart, plot_UMAP_1 ... plot_UMAP_<MAX_GROUP_PLOTS>; the page only holds as many as are picked
  for (i in seq_len(MAX_GROUP_PLOTS)) {
    local({
      i <- i
      for (spec in list(c("UMAP", "umap_1", "umap_2"), c("PCA", "pca_1", "pca_2"))) {
        local({
          spec <- spec
          id <- paste0("plot_", spec[[1]], "_", i)
          output[[id]] <- renderPlot(height = function() scatter_height(id), alt = chart_alt(spec[[1]], i), {
            req(i <= n_group_plots())
            remember(id, scatter_plot(spec[[2]], spec[[3]], i, id))
          })
        })
      }
    })
  }
  # Like Seurat's VlnPlot: one violin per cluster, a panel per gene
  output$plot_ViolinPlot <- renderPlot(height = function() as.integer(max(350, 230 * n_genes() + 30)), alt = chart_alt("ViolinPlot"), {
    d <- plot_data()
    df <- long_expression(d)
    # Every cell is drawn as a jittered point over its violin, unless the boxplot or the median is picked, which replace the points.
    # Split by: within each cluster one violin per split value, side by side and colored by the value (clusters are colored otherwise)
    split <- !is.null(d$splits)
    sel <- selection()
    dodge <- position_dodge(width = 0.9)
    p <- if (split) {
      ggplot(df, aes(cluster, value, fill = spl)) +
        geom_violin(scale = "width", adjust = 1, trim = TRUE, linewidth = 0.3, position = dodge) +
        scale_fill_manual(values = colorblind_palette(nlevels(df$spl)), drop = FALSE, name = NULL)
    } else {
      ggplot(df, aes(cluster, value, fill = cluster)) +
        geom_violin(scale = "width", adjust = 1, trim = TRUE, linewidth = 0.3) +
        scale_fill_manual(values = colorblind_palette(nlevels(df$cluster)), drop = FALSE)
    }
    if (sel$violin_box) {
      p <- p + geom_boxplot(width = 0.1, fill = "white", linewidth = 0.3, outlier.shape = NA, position = dodge, show.legend = FALSE)
    }
    if (!sel$violin_box && !sel$violin_median) {
      p <- p +
        if (split) {
          geom_point(
            position = position_jitterdodge(jitter.width = 0.4, dodge.width = 0.9, seed = 1),
            size = 0.3,
            alpha = 0.4,
            color = "black",
            show.legend = FALSE
          )
        } else {
          geom_jitter(width = 0.2, height = 0, size = 0.3, alpha = 0.4, color = "black", show.legend = FALSE)
        }
    }
    if (sel$violin_median) {
      p <- p +
        stat_summary(
          fun = median,
          geom = "point",
          shape = 23,
          size = 2.5,
          fill = "white",
          color = "black",
          position = dodge,
          show.legend = FALSE
        )
    }
    p <- p +
      facet_wrap(~gene, ncol = 1, scales = "free_y", strip.position = "left") +
      labs(x = NULL, y = "Expression") +
      theme_classic(base_size = 14) +
      theme(
        legend.position = if (split) "right" else "none",
        strip.background = element_blank(),
        strip.placement = "outside",
        strip.text.y.left = element_text(angle = 0),
        axis.text.x = element_text(angle = 45, hjust = 1)
      )
    remember("plot_ViolinPlot", p)
  })

  # Mean expression and share of cells expressing, per cluster and gene (the numbers behind the dot plot and the heatmap)
  cluster_summary <- function(df) {
    stats <- aggregate(value ~ cluster + gene, df, function(v) c(avg = mean(expm1(v)), pct = 100 * mean(v > 0)))
    out <- data.frame(cluster = stats$cluster, gene = stats$gene, avg = stats$value[, "avg"], pct = stats$value[, "pct"])
    # Scaled per gene across clusters, clipped like Seurat (-2.5 .. 2.5); a flat gene has no spread to scale
    out$scaled <- ave(log1p(out$avg), out$gene, FUN = function(v) if (length(v) < 2 || sd(v) == 0) 0 else as.vector(scale(v)))
    out$scaled <- pmax(pmin(out$scaled, 2.5), -2.5)
    out
  }

  # ---- dot plot ------------------------------------------------------------------------------------------------------------------------
  # The axes as of the last press of Update plots (see dot_axes), whether each gene gets its own graph (always when the genes are on
  # neither axis, as then a graph is a grid of x values by y rows) and the scale the colors share
  dot_spec <- reactive({
    req(has_clusters())
    sel <- selection()
    ax <- dot_axes(sel$dot_x, sel$dot_y)
    ax$per_gene <- ax$gene_axis == "none" || isTRUE(sel$dot_per_gene)
    ax$scale <- if (identical(sel$dot_scale, "global")) "global" else "graph"
    ax$cols <- c(if (ax$x != GENE_AXIS) ax$x, if (!identical(ax$y, GENE_AXIS)) ax$y)
    ax
  })
  n_dot_graphs <- reactive({
    genes <- n_items()
    if (genes == 0 || !dot_spec()$per_gene || dot_shared()) 1 else min(genes, MAX_DOT_PLOTS)
  })
  # Graphs that share a color scale are drawn as one chart with one legend (as the gene panels of the UMAP are), so the shared scale
  # reads as one: one gene per graph, more than one graph, and the shared scale picked
  dot_shared <- reactive(dot_spec()$per_gene && dot_spec()$scale == "global" && n_items() > 1)

  # The numbers behind the dot plot: per gene, x value and row, the percent of cells expressing and the average expression (and its z-score,
  # scaled per gene across the dots of its graph, or across all dots of all graphs when the graphs share one scale, clipped like Seurat).
  # The row and column filters come first, so the scale is relative to what is shown; combinations without cells have no row.
  dot_data <- reactive({
    d <- plot_data()
    sp <- dot_spec()
    sel <- selection()
    shiny::validate(shiny::need(length(d$genes) > 0, "Pick at least one gene or gene group, then press Update plots."))
    cells <- d$cells
    n <- nrow(cells)
    x_at <- if (sp$x != GENE_AXIS) 1L else 0L
    xv <- if (sp$x != GENE_AXIS) cells$dot1
    ylist <- if (!identical(sp$y, GENE_AXIS)) lapply(seq_along(sp$y), function(k) cells[[paste0("dot", x_at + k)]])
    yk <- if (!is.null(ylist)) dot_keys(ylist)
    keep <- rep(TRUE, n)
    if (!is.null(yk) && length(sel$dot_filter_y)) {
      keep <- keep & yk %in% sel$dot_filter_y
    }
    if (!is.null(xv) && length(sel$dot_filter_x)) {
      keep <- keep & xv %in% sel$dot_filter_x
    }
    shiny::validate(shiny::need(any(keep), "No cells match the row and column filters"))
    notes <- character()
    y_levels <- if (!is.null(yk)) dot_key_levels(sp$y, lapply(ylist, `[`, keep))
    # With a row filter the rows are drawn in the order they are listed in it (drag the entries to reorder), before the cap below
    if (!is.null(y_levels) && length(sel$dot_filter_y)) {
      y_levels <- intersect(sel$dot_filter_y, y_levels)
    }
    if (length(y_levels) > MAX_DOT_ROWS) {
      notes <- c(notes, sprintf("Showing the first %d of %d rows; use the row filter to pick others.", MAX_DOT_ROWS, length(y_levels)))
      y_levels <- head(y_levels, MAX_DOT_ROWS)
      keep <- keep & yk %in% y_levels
    }
    idx <- which(keep)
    xv <- xv[idx]
    yk <- yk[idx]
    expr <- d$expr[idx, , drop = FALSE]
    x_levels <- if (!is.null(xv)) level_order(sp$x, xv)
    if (!is.null(x_levels) && length(sel$dot_filter_x)) {
      x_levels <- intersect(sel$dot_filter_x, x_levels)
    }

    # The genes drawn: a graph each (up to MAX_DOT_PLOTS), or all on one graph, as many as there are rows when they are the rows
    genes <- if (sp$per_gene) {
      head(d$genes, MAX_DOT_PLOTS)
    } else if (sp$gene_axis == "y") {
      head(d$genes, MAX_DOT_ROWS)
    } else {
      d$genes
    }
    if (length(genes) < length(d$genes)) {
      notes <- c(notes, sprintf("Showing the first %d of %d genes.", length(genes), length(d$genes)))
    }
    expr <- expr[, seq_along(genes), drop = FALSE]

    # Percent expressing and average expression per group of cells (an x value and a row), for every gene at once
    gx <- if (is.null(xv)) rep("", length(idx)) else xv
    gy <- if (is.null(yk)) rep("", length(idx)) else yk
    key <- paste(gx, gy, sep = "\r")
    gi <- match(key, unique(key))
    count <- tabulate(gi)
    avg <- rowsum(expm1(expr), gi) / count
    pct <- rowsum(expr * 0 + (expr > 0), gi) / count * 100
    first <- match(seq_along(count), gi)
    sm <- do.call(
      rbind,
      lapply(seq_along(genes), function(k) {
        data.frame(gene = genes[[k]], xv = gx[first], yv = gy[first], avg = avg[, k], pct = pct[, k], stringsAsFactors = FALSE)
      })
    )
    graphs <- if (sp$per_gene) as.list(genes) else list(genes)
    z <- function(v) if (length(v) < 2 || sd(v) == 0) rep(0, length(v)) else as.vector(scale(v))
    val <- log1p(sm$avg)
    sm$scaled <- if (sp$scale == "global" && length(graphs) > 1) z(val) else ave(val, sm$gene, FUN = z)
    sm$scaled <- pmax(pmin(sm$scaled, 2.5), -2.5)
    list(sm = sm, spec = sp, graphs = graphs, x_levels = x_levels, y_levels = y_levels, notes = notes)
  })

  # What graph i shows on each axis: its genes, or the values of the column(s) picked
  dot_axis_levels <- function(dd, i) {
    list(
      x = if (dd$spec$gene_axis == "x") dd$graphs[[i]] else dd$x_levels,
      y = if (dd$spec$gene_axis == "y") dd$graphs[[i]] else dd$y_levels
    )
  }
  # With one gene per graph and the genes on an axis, that axis holds a single dot's worth and the graph title names the gene instead
  dot_axis_hidden <- function(sp) {
    list(x = sp$gene_axis == "x" && sp$per_gene, y = sp$gene_axis == "y" && sp$per_gene)
  }
  # Room the tilted x labels take below the dots, and how far they reach to the left of the first dot beyond the row labels
  dot_label_room <- function(lv) as.integer(4 * max(nchar(lv)))

  dot_box_width <- function(size) {
    dd <- dot_data()
    lv <- dot_axis_levels(dd, 1)
    # A single column of dots: the row labels, one dot and the legend (and wide enough for the Save as buttons under it)
    if (dd$spec$gene_axis == "x" && dd$spec$per_gene && length(dd$graphs) == 1) as.integer(max(340, min(size, 190 + 6 * max(nchar(lv$y))))) else size
  }

  # Like Seurat's DotPlot: dot size is the percent of cells expressing, color the scaled average expression
  dot_panel <- function(i, caption = TRUE) {
    dd <- dot_data()
    sp <- dd$spec
    genes <- dd$graphs[[i]]
    sm <- dd$sm[dd$sm$gene %in% genes, , drop = FALSE]
    lv <- dot_axis_levels(dd, i)
    sm$px <- factor(if (sp$gene_axis == "x") sm$gene else sm$xv, levels = lv$x)
    sm$py <- factor(if (sp$gene_axis == "y") sm$gene else sm$yv, levels = lv$y)
    hide <- dot_axis_hidden(sp)
    # Graphs that share a scale share its limits (and so their colors mean the same), as the gene panels of the UMAP do
    shared <- sp$scale == "global" && length(dd$graphs) > 1
    limits <- range(if (shared) dd$sm$scaled else sm$scaled)
    if (diff(limits) == 0) {
      limits <- limits + c(-1, 1)
    }
    p <- ggplot(sm, aes(px, py, size = pct, color = scaled)) +
      geom_point() +
      scale_size(range = c(0, 8), limits = c(0, 100)) +
      scale_color_viridis_c(option = "plasma", direction = -1, begin = 0.1, end = 0.9, limits = limits) +
      # The first row is at the top, so the order of the row filter reads from the top down
      scale_y_discrete(limits = rev) +
      labs(
        x = NULL,
        y = NULL,
        size = "% expressed",
        color = if (shared) "Avg. expression\n(scaled across\nall graphs)" else "Avg. expression\n(scaled)",
        title = if (sp$per_gene) genes[[1]],
        caption = if (caption && length(dd$notes)) paste(dd$notes, collapse = "\n")
      ) +
      theme_classic(base_size = 14) +
      theme(
        axis.text.x = if (hide$x) element_blank() else element_text(angle = 45, hjust = 1),
        axis.ticks.x = if (hide$x) element_blank() else element_line(),
        axis.text.y = if (hide$y) element_blank() else element_text(),
        axis.ticks.y = if (hide$y) element_blank() else element_line(),
        panel.grid.major = element_line(color = "grey92"),
        plot.caption = element_text(hjust = 0),
        # The first tilted x label reaches to the left of the first dot, past the row labels: make room so it is not cut off
        plot.margin = margin(
          t = 5,
          r = 5,
          b = 5,
          l = if (hide$x) 5 else max(5, min(150, dot_label_room(lv$x) - 6 * if (hide$y) 0 else max(nchar(lv$y))))
        )
      )
    p
  }

  # How many graphs sit side by side in the one chart of graphs that share a color scale: as many as fit, a graph needing its row labels
  # and its columns of dots
  dot_ncol <- function(dd, id) {
    lv <- dot_axis_levels(dd, 1)
    hide <- dot_axis_hidden(dd$spec)
    cell_w <- 60 + (if (hide$y) 0 else 6 * max(nchar(lv$y))) + 26 * length(lv$x)
    max(1, min(length(dd$graphs), floor((plot_width(id) - 150) / cell_w)))
  }
  # One graph, or, with a shared color scale, all of them in one chart with one legend
  dot_plot <- function(i, id) {
    if (!dot_shared()) {
      return(dot_panel(i))
    }
    dd <- dot_data()
    wrap_plots(lapply(seq_along(dd$graphs), dot_panel, caption = FALSE), ncol = dot_ncol(dd, id), guides = "collect") +
      plot_annotation(caption = if (length(dd$notes)) paste(dd$notes, collapse = "\n"), theme = theme(plot.caption = element_text(hjust = 0)))
  }

  # One output per graph, plot_DotPlot_1 ... plot_DotPlot_<MAX_DOT_PLOTS>; the page only holds as many as there are
  for (i in seq_len(MAX_DOT_PLOTS)) {
    local({
      i <- i
      id <- paste0("plot_DotPlot_", i)
      height <- function() {
        tryCatch(
          {
            dd <- dot_data()
            lv <- dot_axis_levels(dd, i)
            hide <- dot_axis_hidden(dd$spec)
            x_room <- if (hide$x) 0L else dot_label_room(lv$x)
            extra <- (if (dd$spec$per_gene) 30L else 0L) + (if (length(dd$notes)) 20L * length(dd$notes) else 0L)
            panel <- 110 + x_room + 28 * length(lv$y) + extra
            # The graphs of a shared scale are one chart, in rows of dot_ncol graphs
            if (dot_shared()) {
              panel <- panel * ceiling(length(dd$graphs) / dot_ncol(dd, id))
            }
            # The legends (color bar and sizes) need about 380 px, so a graph of a few rows is not shorter than that
            as.integer(max(380, panel))
          },
          error = function(e) 350L
        )
      }
      output[[id]] <- renderPlot(height = height, alt = chart_alt("DotPlot", i), {
        req(i <= n_dot_graphs())
        remember(id, dot_plot(i, id))
      })
    })
  }

  # The column whose values name the outlines of the tissue map: tissue_type, else the cell labels (with a note under the plot)
  tissue_col <- reactive(if (TISSUE_COL %in% columns()) TISSUE_COL else label_col())
  tissue_note <- reactive(
    if (TISSUE_COL %in% columns()) NULL else sprintf("No %s column in this dataset; outlines are matched to %s.", TISSUE_COL, label_col())
  )

  # What the tissue plot draws, as a ggPlantmap table: with genes picked, one copy of the map per gene with the average expression of each
  # outline's cell type (ggPlantmap.merge adds the values; avg_expression is log1p of the dot plot's average, pct_expressed its % of
  # cells expressing; NA for outlines whose ROI.name matches no drawn cell type); without, the map with its cell type. Also what the hover reads.
  tissue_data <- reactive({
    shiny::validate(shiny::need(!is.null(TISSUE_PLOT), "This dataset has no tissue map."))
    d <- plot_data()
    # The cells that pass the filters, by their tissue instead of their cell label (the rest of the plot data is shared with the other plots)
    tissue <- as.character(dbGetQuery(con, cells_sql(dbQuoteIdentifier(con, tissue_col())))[[1]])[d$keep_idx]
    d$cells$cluster <- tissue
    d$clusters <- level_order(tissue_col(), tissue)
    map <- TISSUE_PLOT
    cells <- map
    cells$cell_type <- factor(ifelse(map$ROI.name %in% d$clusters, map$ROI.name, NA), levels = d$clusters)
    if (length(d$genes) > 0) {
      sm <- cluster_summary(long_expression(d))
      quant <- do.call(
        rbind,
        lapply(d$genes, function(g) {
          s <- sm[sm$gene == g, ]
          values <- data.frame(ROI.name = as.character(s$cluster), avg_expression = log1p(s$avg), pct_expressed = s$pct)
          cbind(ggPlantmap.merge(map, values, id.x = "ROI.name"), gene = g)
        })
      )
      quant$gene <- factor(quant$gene, levels = d$genes)
      list(table = quant, genes = TRUE, d = d, cells = cells)
    } else {
      list(table = cells, genes = FALSE, d = d, cells = cells)
    }
  })

  # Drawn with ggPlantmap: ggPlantmap.heatmap fills each outline with its average expression, a panel per gene; without genes
  # ggPlantmap.plot fills it with the cell type's color. Outlines that match no drawn cell type stay grey.
  # The map keeps its proportions and sits in the middle of the chart, so any height beyond the panels' shows as white space above and
  # below: the height is that of the panels (the chart width less the legend, shared by the columns, times the map's height/width),
  # their titles and the caption, estimated a little short, which only narrows the panels
  output$plot_TissuePlot <- renderPlot(
    alt = chart_alt("TissuePlot"),
    height = function() {
      panels <- n_genes()
      cols <- ceiling(sqrt(panels))
      strip <- if (n_items() > 0) 25 else 0
      as.integer(max(150, ceiling(panels / cols) * (tissue_panel_width("plot_TissuePlot") * tissue_aspect() + strip) + 20))
    },
    {
      td <- tissue_data()
      d <- td$d
      p <- if (td$genes) {
        ggPlantmap.heatmap(td$table, value.quant = avg_expression) +
          scale_fill_viridis_c(option = "plasma", direction = -1, begin = 0.1, end = 0.9, na.value = "grey85") +
          labs(fill = "Avg. expression", caption = tissue_note()) +
          facet_wrap(~gene, ncol = ceiling(sqrt(length(d$genes)))) +
          theme(text = element_text(size = 14))
      } else {
        tissue_cell_type_plot(td)
      }
      remember("plot_TissuePlot", p)
    }
  )

  # The map's height / width, and the width of one map panel in a tissue chart (the chart width less the legend, shared by the gene panels'
  # columns). The cell type chart uses the panel width of the gene chart, so its map is the same size as a gene panel's.
  tissue_aspect <- function() {
    if (is.null(TISSUE_PLOT)) 1 else diff(range(TISSUE_PLOT$y)) / max(diff(range(TISSUE_PLOT$x)), 1e-9)
  }
  tissue_panel_width <- function(id) {
    genes <- n_items()
    legend <- if (genes > 0) 110 else 170
    max(100, (plot_width(id) - legend) / ceiling(sqrt(max(1, genes))))
  }

  # The tissue map filled with each outline's cell type (outlines that match no drawn cell type stay grey), labeled when Label clusters is on;
  # drawn alone without genes and, with genes, as its own chart above the expression panels
  tissue_cell_type_plot <- function(td) {
    d <- td$d
    p <- ggPlantmap.plot(td$cells, layer = cell_type) +
      scale_fill_manual(
        values = setNames(colorblind_palette(length(d$clusters)), d$clusters),
        na.value = "grey85",
        drop = TRUE,
        name = NULL
      ) +
      labs(caption = tissue_note()) +
      theme(text = element_text(size = 14))
    if (isTRUE(d$label)) {
      # A label at the middle of the corners of each outline that has a cell type
      centers <- aggregate(cbind(x, y) ~ ROI.id + ROI.name, td$cells[td$cells$ROI.name %in% d$clusters, ], function(v) mean(range(v)))
      p <- p + geom_text(aes(x, y, label = ROI.name), centers, inherit.aes = FALSE, size = 4, check_overlap = TRUE)
    }
    p
  }

  # The numbers of the tissue plot as a table, for whoever cannot hover over the outlines: per outline (and gene) the average expression and
  # % of cells expressing, or without genes the cell type; outlines that match no drawn cell type say so
  tissue_values <- function(td) {
    if (td$genes) {
      v <- unique(td$table[c("ROI.name", "gene", "avg_expression", "pct_expressed")])
      data.frame(
        Outline = v$ROI.name,
        Gene = as.character(v$gene),
        `Avg. expression` = ifelse(is.na(v$avg_expression), "no matching cell type", as.character(signif(v$avg_expression, 3))),
        `% of cells expressing` = ifelse(is.na(v$pct_expressed), "", as.character(round(v$pct_expressed, 1))),
        check.names = FALSE
      )
    } else {
      v <- unique(td$table[c("ROI.name", "cell_type")])
      data.frame(
        Outline = v$ROI.name,
        `Cell type` = ifelse(is.na(v$cell_type), "no matching cell type", as.character(v$cell_type)),
        check.names = FALSE
      )
    }
  }
  output$tissue_values <- renderTable(tissue_values(tissue_data()), striped = TRUE, spacing = "xs")

  # The cell type map shown with the gene panels, so the outlines can be read against their cell types
  output$plot_TissueCells <- renderPlot(
    alt = chart_alt("TissueCells"),
    height = function() {
      as.integer(max(150, tissue_panel_width("plot_TissueCells") * tissue_aspect() + 20))
    },
    remember("plot_TissueCells", tissue_cell_type_plot(tissue_data()))
  )

  # The box that follows the mouse over the tissue plot: the outline's name and, with genes, the gene (the panel hovered) with its average
  # expression and % of cells expressing. It sits left of the pointer in the right part of the chart, so it stays inside it.
  tissue_tip_ui <- function(h, tbl, genes, id) {
    if (is.null(h)) {
      return(NULL)
    }
    if (genes) {
      if (is.null(h$panelvar1)) {
        return(NULL)
      }
      tbl <- tbl[as.character(tbl$gene) == as.character(h$panelvar1), , drop = FALSE]
    }
    hit <- outline_at(tbl, h$x, h$y)
    if (is.null(hit)) {
      return(NULL)
    }
    body <- if (genes) {
      if (is.na(hit$avg_expression)) {
        list(tags$b(hit$ROI.name), tags$br(), "no matching cell type")
      } else {
        list(
          tags$b(hit$ROI.name),
          tags$br(),
          paste0(hit$gene, ": ", signif(hit$avg_expression, 3), " avg. expression"),
          tags$br(),
          paste0(round(hit$pct_expressed, 1), "% of cells expressing")
        )
      }
    } else {
      list(tags$b(hit$ROI.name), if (is.na(hit$cell_type)) list(tags$br(), "no matching cell type"))
    }
    x <- h$coords_css$x
    side <- if (x > plot_width(id) * 0.6) {
      sprintf("right: %dpx;", as.integer(plot_width(id) - x + 12))
    } else {
      sprintf("left: %dpx;", as.integer(x + 12))
    }
    tags$div(
      style = paste0(
        "position: absolute; z-index: 100; pointer-events: none; padding: 4px 8px; font-size: 12px; background: rgba(255, 255, 255, 0.95); ",
        "border: 1px solid #ccc; border-radius: 4px; ",
        side,
        sprintf(" top: %dpx;", as.integer(h$coords_css$y + 12))
      ),
      body
    )
  }

  output$tissue_tip <- renderUI({
    h <- input$tissue_hover
    if (is.null(h)) {
      return(NULL)
    }
    td <- tissue_data()
    tissue_tip_ui(h, td$table, td$genes, "plot_TissuePlot")
  })

  # The same box over the cell type chart shown with the gene panels: the outline's name (and that it matches no cell type)
  output$tissue_cells_tip <- renderUI({
    h <- input$tissue_cells_hover
    if (is.null(h)) {
      return(NULL)
    }
    tissue_tip_ui(h, tissue_data()$cells, FALSE, "plot_TissueCells")
  })

  # Like Seurat's DoHeatmap, one heatmap per Group by column (i-th of them): a column per cell, grouped by cell label under a colored identity bar with the group names above it, a row
  # per picked gene, on magenta -> black -> yellow over the drawn range after clipping to -2.5 .. 2.5. The values are the object's scale.data (written by the
  # preprocess), left as they are when cells are filtered out; a gene that is not in scale.data (it usually holds only the variable
  # features), or all genes in a dataset processed before scale.data was written, are z-scored across the drawn cells instead.
  heatmap_plot <- function(i) {
    d <- plot_data()
    shiny::validate(shiny::need(length(d$genes) > 0, "Pick at least one gene or gene group, then press Update plots."))
    expr <- d$expr
    cells <- d$cells
    idx <- d$keep_idx
    caption <- NULL
    if (nrow(expr) > MAX_HEATMAP_CELLS) {
      # one pixel per cell is the most the plot can show; keep a fixed random sample
      set.seed(1)
      keep <- sort(sample(nrow(expr), MAX_HEATMAP_CELLS))
      caption <- sprintf("Showing a random %s of %s cells", format(MAX_HEATMAP_CELLS, big.mark = ","), format(nrow(expr), big.mark = ","))
      expr <- expr[keep, , drop = FALSE]
      cells <- cells[keep, , drop = FALSE]
      idx <- idx[keep]
    }
    # The group scores (the first columns) are not in scale.data: they are scaled across the drawn cells, like a gene it does not hold
    z <- if (has_scaled) scaled_matrix(d$gene_ids, d$n_total)[idx, , drop = FALSE] else matrix(NA_real_, nrow(expr), ncol(expr))
    scores <- seq_len(d$n_group_items)
    missing <- which(colSums(!is.na(z)) == 0)
    for (j in missing) {
      z[, j] <- as.vector(scale(expr[, j]))
    }
    z[is.nan(z)] <- 0 # a gene that does not vary has nothing to scale
    missing <- setdiff(missing, scores)
    if (length(missing) > 0 && has_scaled) {
      caption <- paste(
        c(caption, paste("Not in scale.data, so scaled across the drawn cells:", paste(d$genes[missing], collapse = ", "))),
        collapse = "\n"
      )
    }
    # Cells are grouped by this heatmap's Group by column (the cell labels unless changed), in the object's level order
    grp <- cells[[paste0("grp", i)]]
    group <- factor(grp, levels = level_order(d$group_cols[[i]], grp))
    ord <- order(group)
    group <- group[ord]
    z <- pmax(pmin(z[ord, , drop = FALSE], 2.5), -2.5)
    n <- nrow(z)
    g <- ncol(z)
    # Like DoHeatmap's draw.lines: a blank stretch (0.25% of the cells) between groups, which also separates the bar blocks
    runs <- rle(as.integer(group))
    gap <- ceiling(0.0025 * n)
    ends <- cumsum(runs$lengths)
    starts <- ends - runs$lengths + 1
    shift <- gap * (seq_along(runs$lengths) - 1)
    x <- seq_len(n) + rep(shift, times = runs$lengths)
    total <- n + gap * (length(runs$lengths) - 1)
    full <- matrix(NA_real_, nrow = total, ncol = g) # the gaps stay NA, drawn in the background color
    full[x, ] <- z
    df <- data.frame(x = rep(seq_len(total), times = g), y = rep(rev(seq_len(g)), each = total), value = as.vector(full))
    # The identity bar: a thin block per group, set apart from the heat (sizes are fractions of the heat's height)
    bar_bottom <- g + 0.5 + 0.06 * g
    bar_top <- bar_bottom + 0.03 * g
    bar_start <- starts + shift - 0.5
    bar_end <- ends + shift + 0.5
    # The labels are angled 45 degrees, so they rise (and the last one runs to the right) by about 0.7 of their width, about 7 px a character
    # at this size (a plot pixel is a point here). Room is made for the longest label above the bar and for the last one at the right.
    labels <- levels(group)[runs$values]
    top_margin <- ceiling(0.71 * 7.2 * max(nchar(labels)) + 30)
    right_margin <- max(40, ceiling(0.71 * 7.2 * nchar(labels[[length(labels)]]) + 10))
    ggplot(df, aes(x, y, fill = value)) +
      geom_raster() +
      annotate(
        "rect",
        xmin = bar_start,
        xmax = bar_end,
        ymin = bar_bottom,
        ymax = bar_top,
        fill = colorblind_palette(nlevels(group))[runs$values]
      ) +
      annotate("text", x = (bar_start + bar_end) / 2, y = bar_top + 0.02 * g, label = labels, angle = 45, hjust = 0, vjust = 0, size = 5) +
      # DoHeatmap spreads its three colors over the range of the values drawn, so the lowest value is always magenta and the highest yellow
      scale_fill_gradientn(colors = c("#FF00FF", "#000000", "#FFFF00"), na.value = "white", name = "Expression") +
      scale_x_continuous(expand = c(0, 0)) +
      scale_y_continuous(breaks = rev(seq_len(g)), labels = d$genes, expand = c(0, 0)) +
      coord_cartesian(clip = "off") +
      labs(x = NULL, y = NULL, caption = caption, title = if (length(d$group_cols) > 1) d$group_cols[[i]]) +
      theme_minimal(base_size = 14) +
      theme(
        panel.grid = element_blank(),
        axis.text.x = element_blank(),
        axis.ticks = element_blank(),
        # With a title, it sits above the room kept for the labels; without one that room is the top margin
        plot.margin = margin(t = if (length(d$group_cols) > 1) 5 else top_margin, r = right_margin, b = 5, l = 5),
        plot.title = element_text(margin = margin(b = top_margin))
      )
  }

  # One output per group by column, plot_Heatmap_1 ... plot_Heatmap_<MAX_GROUP_PLOTS>; the page only holds as many as are picked
  for (i in seq_len(MAX_GROUP_PLOTS)) {
    local({
      i <- i
      id <- paste0("plot_Heatmap_", i)
      output[[id]] <- renderPlot(height = function() as.integer(max(350, 150 + 30 * n_genes())), alt = chart_alt("Heatmap", i), {
        req(i <= n_heatmaps())
        remember(id, heatmap_plot(i))
      })
    })
  }

  # One handler per chart and format, saved at the size it has on screen (a plot pixel is a point, so the type keeps its size); PNG at
  # 300 dpi. Registered only for viewers with DOWNLOAD access or above, so no other viewer has a download URL to call.
  if (can_download) {
    plot_height <- function(id) session$clientData[[paste0("output_", id, "_height")]] %||% 600
    group_ids <- c(
      as.vector(outer(c("plot_UMAP_", "plot_PCA_", "plot_Heatmap_"), seq_len(MAX_GROUP_PLOTS), paste0)),
      paste0("plot_DotPlot_", seq_len(MAX_DOT_PLOTS))
    )
    for (id in c(group_ids, "plot_ViolinPlot", "plot_TissuePlot", "plot_TissueCells")) {
      for (ext in names(DOWNLOAD_FORMATS)) {
        local({
          id <- id
          ext <- ext
          output[[paste0("download_", id, "_", ext)]] <- downloadHandler(
            filename = function() paste0(sub("^plot_", "", id), ".", ext),
            content = function(file) {
              p <- drawn[[id]]
              req(p)
              device <- switch(ext, png = "png", pdf = "pdf", svg = grDevices::svg)
              size <- isolate(c(plot_width(id), plot_height(id))) / 72
              ggsave(file, p, device = device, width = size[[1]], height = size[[2]], units = "in", dpi = 300)
            }
          )
        })
      }
    }
  }
}

shinyApp(ui, server)
