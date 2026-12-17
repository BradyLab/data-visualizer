# Shiny viewer

Interactive plots for one dataset, shown in an iframe on the dataset page. The Shiny server is private: the Express backend proxies
`/shiny/<dataset slug>/...` to it after checking the viewer ticket/cookie and the dataset permissions
(`backend-express/src/middleware/shinyProxy.ts`), and tells the app who is asking (dataset id, offered plots). Shiny Server does not hand request headers to the app, so Express signs them into
`?ctx=<payload>.<hmac>` in the iframe URL with `SHINY_SECRET` (set the same value for Express and Shiny); the app verifies it.

- `app/` the Shiny app (served by Shiny Server at `/app/`). No Seurat: it reads Parquet through DuckDB.
- `preprocess/` job that turns a Seurat `.rds` into that Parquet.

## How the Parquet gets made

Uploading an RDS (tus upload finishing in `backend-express/src/services/tus.ts`) calls `processing.start(dataset id)`
(`backend-express/src/services/processing.ts`), which sets the dataset's `status` to `PROCESSING`, queues a job, and has
`preprocess/preprocess.R <rds> <PARQUET_DIR>/<dataset id>` run:

- **In Docker (the dev setup):** by the `preprocess` compose service. The backend drops a job file into `data/jobs/pending/`
  (`PREPROCESS_SPOOL_DIR=/data/jobs`) and the worker (`preprocess/worker.sh`, same image as the preprocess job) picks it up, runs R, and
  reports `ok`/`fail` plus the end of R's output in `data/jobs/done/`. No Docker socket or R is needed in the backend. If no worker takes
  the job within a minute (`PREPROCESS_PICKUP_TIMEOUT_MS`) the dataset is marked `FAILED` with a hint. Check the worker with
  `docker compose logs preprocess`. The worker only accepts an `.rds` under `data/uploads/rds` and an output folder directly under
  `data/parquet`.
- **Without Docker:** leave `PREPROCESS_SPOOL_DIR` unset and the backend runs `Rscript` itself (`PREPROCESS_COMMAND`/`PREPROCESS_SCRIPT`), so
  that machine needs R with Seurat, arrow and Matrix (see `preprocess/Dockerfile` for the system libraries).

- **On a big machine (large datasets):** with `PREPROCESS_MODE=auto` or `remote` (see [`backend-express/README.md`](../backend-express/README.md#large-memory-worker)),
  datasets that do not fit this server's memory wait as `WAITING_FOR_LARGE_MEMORY` until `preprocess/cluster/cluster-worker.sh` picks them up. It runs on the
  school's cluster as a Slurm job (`preprocess/cluster/cluster-worker.sbatch`: set the lab's `--account`, `--mem` and the settings file described in its comments),
  asks the app for work over HTTPS with the `REMOTE_WORKER_TOKEN` (kept in a `chmod 600` file, never on a command line), downloads the `.rds`, runs the same
  `preprocess.R` from the preprocess image with Apptainer (`preprocess/cluster/refresh-image.sh`, which the sbatch file runs first, keeps the `.sif` in step with the registry: it compares digests and pulls only a changed image, and keeps the old one as `.sif.prev`),
  uploads the Parquet files and exits after an hour with nothing to do (`IDLE_EXIT_SECONDS`). Needs only bash, curl, `timeout` and Apptainer on the cluster. A job that
  is cut off (Slurm time limit, `scancel`) is not reported: the app gives it to the next worker once the heartbeats have stopped for 15 minutes. Start the
  worker whenever the app (or the lab's email notice) says a dataset is waiting. `preprocess/cluster/cluster-test.sh` runs the same image on an `.rds` already on the cluster, without the app, to measure time and peak memory.

Either way:

- one job at a time (a 15-25 GB object needs tens of GB of RAM: give Docker enough memory); a re-upload during a job stops it and processes
  the new file
- success sets `READY`; an error or timeout (`PREPROCESS_TIMEOUT_MS`, default 6 h) sets `FAILED` with the end of R's error output in
  `statusMessage` (absolute paths are cut down to the file name; the full text is in the backend log). A failed run never deletes Parquet that is already in the dataset's folder
- while the dataset is not `READY` the viewer is closed (`POST /datasets/:id/viewer` answers 409 and open viewers lose access); the dataset
  page shows the state, and editors get a **Try again** button (`POST /datasets/:id/reprocess`)
- unfinished jobs are queued again when the backend restarts; deleting a dataset removes its Parquet folder, and deleting its current `.rds` file removes the Parquet too and puts the dataset back to `PROCESSING` (waiting for a new upload)
- `PARQUET_DIR` defaults to `data/parquet` (a sibling of the uploads folder); Shiny reads the same folder
- Shiny opens one in-memory DuckDB per viewing session. `DUCKDB_MEMORY_LIMIT` (for example `1500MB`) and `DUCKDB_THREADS` cap each one; unset, DuckDB uses
  every core and 80% of the machine's RAM per connection, which can exceed a container's memory limit. `docker-compose.prod.yml` sets both (and limits on the
  container); development leaves them unset

Datasets created before this existed stay `PROCESSING` until someone presses **Try again** (or re-uploads).

## Parquet layout

One folder per dataset, `<PARQUET_DIR>/<dataset uuid>/` (`data/parquet/` in the Docker setup, mounted read-only into Shiny):

| File | Columns |
| --- | --- |
| `cells.parquet` | `barcode`, `umap_1`, `umap_2`, `pca_1`..`pca_10`, then every metadata column of the object |
| `genes.parquet` | `gene_idx` (0-based), `gene`, `is_variable`, and `display_name` when the assay's feature metadata has a column of that name (the viewer shows it instead of `gene`, falling back to `gene` where it is empty) |
| `expression.parquet` | `gene_idx`, `cell_idx` (0-based row of `cells.parquet`), `value`; non-zero entries only, sorted by `gene_idx` |
| `column_levels.parquet` | `column`, `level_idx` (0-based), `level`: the level order of every factor column of the metadata, which the viewer uses to order cell labels, legends, panels and heatmap groups (other values are sorted; datasets without the file are sorted) |
| `scale_data.parquet` | `gene_idx`, `cell_idx`, `value` (float32): the assay's `scale.data` (usually the variable features only), dense, sorted by `gene_idx`; not written when the object has none |

Planned additions (not produced yet): cluster markers, PCA loadings/variance.
The original `.rds` stays in `data/uploads/rds` for downloads; the Parquet is derived and can be rebuilt.

## Plots

The **Pick your plots** box in the viewer chooses which plots show (applied with **Update plots**). It starts with just the UMAP (or the first plot the dataset offers, if it does not offer that) and only offers what the dataset offers.

| Plot | What it shows |
| --- | --- |
| `UMAP`, `PCA` | cells (PC1 vs PC2 for PCA) colored by the cell labels (or **Group by**), or one expression panel per picked gene; **Split by** draws a panel per value of a column |
| `ViolinPlot` | expression of each picked gene per cluster; **Split by** draws, within each cluster, one violin per value of a column |
| `DotPlot` | a dot per gene and row: dot size = % of cells expressing, color = scaled average expression (z-score per gene). Has its own options in place of Group by / Split by, see below |
| `Heatmap` | like Seurat's `DoHeatmap`: a column per cell, grouped by cell label under a colored bar, a row per picked gene, drawing the object's `scale.data` (clipped to ±2.5, colored magenta, black, yellow across the drawn range) with a gap between groups, one heatmap per **Group by** column (titled by the column when there are several); genes missing from it are z-scored across the drawn cells; above 20,000 cells a random sample is drawn |
| `TissuePlot` | like ggPlantmap: the outlines of the dataset's tissue map (below), each filled with the color of the tissue it stands for (the `tissue_type` column, else the cell labels); with genes picked, a panel per gene filled with the average expression (as in the dot plot) of the cells of that type. Outlines that match no drawn cell type stay grey. Hovering an outline shows a tooltip: its name and, with genes picked, the gene of that panel with its average expression and % of cells expressing. Only offered when the dataset has a readable tissue map |

**Cell labels:** cells are labeled by `seurat_annotations` (cell type names) when `cells.parquet` has that column, else by `seurat_clusters`. The cell type picker, the colors and the violin/dot/heat plots all use those labels.

**Group by / Split by** (in the options row above **Update plots**, like Seurat's `group.by` / `split.by`; Group by shows with the UMAP, PCA or heatmap, Split by with the UMAP, PCA or violin plot) list the text, logical and cluster columns with at most 50 values. Group by takes several columns, each drawn as its own chart (up to 8, titled by the column; default: the cell labels, also used when it is emptied). It does not apply to gene panels, as in `FeaturePlot`. Split by draws one panel per value (without genes, each group in each panel gets its own color and label, e.g. `B_CTRL` and `B_STIM`; colors run through the first panel's groups, then the next panel's), or, with genes picked, genes down and values across.

**Dot plot options** (shown with the dot plot; the dot plot has no Group by / Split by): **X axis** is the genes or one metadata column (default: the genes), **Y axis** is one or more metadata columns, or the genes on their own (default: the cell labels). The genes can be on one axis only, and a column on one axis only: picking one removes it from the other axis's list right away (the chart changes at **Update plots**). With several Y columns the rows are the combinations of their values that have cells (joined with " · "). With the genes on an axis, **Each gene on its own graph** (off by default) draws one single-column (or single-row) graph per gene, titled by the gene; with the genes on neither axis there is always one graph per gene, a grid of x values by y rows. With more than one graph, **Color scale** is per graph (each gene's dots scaled across its own graph) or shared by all graphs (one z-score across every dot, so graphs compare to each other; the graphs are then drawn as one chart with one legend, and one set of Save as buttons). **Show only these rows / columns** pick which values are drawn, in the order they are listed (drag the entries to reorder; with nothing picked, the dataset's level order is used); they apply before the scaling, so colors are relative to what is shown. A graph draws at most 50 rows (the first 50, with a note to use the filter), and there are at most 20 graphs (one per gene).

**Saving charts:** anyone (guests included) viewing a PUBLIC dataset, and viewers with DOWNLOAD access or above on any dataset (lab members, owners, admins, and external users granted DOWNLOAD), get **Save as** PNG / PDF / SVG buttons under every chart; with only VIEW access to a non-public dataset there are none. Express signs the flag into the context (`can_download`), and the app only registers the download handlers when it is set. The file is the chart as last drawn, at its size on screen (PNG at 300 dpi).

**Chart width** (a number box in the options row above **Update plots**, 300-1200 px in steps of 50, applies right away) sets the width of every chart; it starts at 600, and picking the violin plot, the heatmap, a dot plot with columns of dots or a **Split by** column sets it to 1200 (move it afterwards if you like). Charts flow left to right and wrap, so when they are narrow enough several sit side by side (the plots you picked, and the group by charts of the UMAP and PCA); a chart is never wider than the page.

**Colors and expression options** (modeled on scCustomize): groups use a colorblind-friendly palette (a list of 20 chosen to stay apart under protanopia, deuteranopia and tritanopia as well as normal vision, each at least 3:1 against the white chart, WCAG 1.4.11; Polychrome 36 beyond 20 groups), and expression uses a plasma gradient where dark is high. On the UMAP and PCA, the cells of every cell type you did not pick in **Pick your cell types** are drawn light grey underneath (with genes picked they count as not expressing). With genes picked, **Grey out expression at or below** (scCustomize's `na_cutoff`; empty, the default, means no cutoff) also draws cells at or below that value in grey, under the expressing cells. **Gene groups**: **Add group** under the pickers makes a group with a name and pasted genes (comma, space or line separated, matched ignoring case; names the dataset lacks are listed under the box; up to 8 groups). A group is drawn as a pair of items, its mean and its median log-normalized expression across its genes, before the single genes, by every plot: the UMAP and PCA (a pair of panels on the same color scale as the genes), the violin plot (two panels), the dot plot (two dots per cluster, or two graphs; a cell counts as expressing when its score is above zero, and the color is the average of the exponentiated score), the tissue plot (two panels) and the heatmap (two rows, scaled across the drawn cells since scale.data does not hold groups). A gene can be in several groups and a group alone is enough to draw a plot. The violin plot can show a boxplot and the median (**Show boxplot**, **Show median**); either replaces the points of the cells.

The violin, dot and heat maps need at least one gene picked. UMAP, PCA and violin draw a panel per gene, and every plot shows all the picked genes.

## Tissue map

The tissue plot draws a [ggPlantmap](https://github.com/leonardojo/ggPlantmap) table, uploaded on the dataset's edit page as a **CSV** (in R: `write.csv(map, "map.csv", row.names = FALSE)`). The backend keeps the current one in
`data/uploads/tissue/<dataset id>_TISSUE_PLOT_v<n>.csv` (type `TISSUE_PLOT`, at most 50 MB), and Shiny reads it from there (mounted read-only, `TISSUE_DIR`). It is plain text on purpose: the viewer never loads an R object from an
upload. The ggPlantmap package is installed in the Shiny image (from GitHub, pinned to a commit in `shiny/Dockerfile`) and does the drawing: `ggPlantmap.merge` adds the average expression of each cell type to the map and
`ggPlantmap.heatmap` / `ggPlantmap.plot` draw it. Columns: `ROI.name` (the cell type an outline stands for, which must equal the values of the dataset's `tissue_type` metadata column, case and spelling, to be colored; without that column the cell labels are used instead, with a note under the plot), `ROI.id` (tells the outlines apart), `x`, `y`, and `point`
(the order of the vertices; the rows are taken to be in order without it); `Level1`, `Level2` and others are ignored. The dataset must also list `TissuePlot` in its plots. It is independent of the preprocessing: uploading a map does not reprocess the dataset.

The backend checks the CSV when the upload finishes (`backend-express/src/services/tissue.ts`) and refuses it with a 400 and the reason, keeping the current map, if the header lacks `ROI.name`, `ROI.id`, `x` or `y`, or no row has numeric `x` and `y` (only the first 64 KB are read). It cannot check that `ROI.name` matches the dataset's cell types: a map that matches none of them draws every outline grey.

## Accessibility

- Every chart has a text description (`chart_description()` in `app/app.R`, passed as `renderPlot(alt = ...)`): the kind of chart, the cells and genes in it and what the colors mean. A new plot type needs its own case there, or its image is read out as just "<kind> chart".
- A hidden status line (`update_status`, a polite live region) tells screen readers what **Update plots** did, including when a plot needs genes and none are picked. The boxes from `output$status` carry `role="alert"` (an unusable viewer link) or `role="status"`.
- `lang` and the page title are set in `fluidPage()`, and the download icons are built with `decorative_icon()` (Shiny's own `icon()` adds ARIA that axe rejects).
- Keyboard focus is outlined in the accent color on the selectize boxes, the number boxes, the buttons and the table toggle (`STYLE`); `!important` is needed because those libraries set `outline: none`. The x that removes a picked item is at least 24 x 24 px.
- The chart width is a number box, not a slider (the slider's tab stop had no role or value for assistive technology).
- The tissue plot's hover values are also in a table under the chart (**Show the values as a table**), so they do not depend on a mouse.
- The page has two labelled regions (**Plot options** and **Charts**) and a heading per chart, hidden on screen (Bootstrap's `sr-only`); the **Save as** buttons name their chart.
- Group colors are at least 3:1 against white (the curated list by construction, `ensure_contrast()` for the Polychrome colors past 20 groups), so points and legend swatches are visible.

## Formatting

The R code (`app/`, `preprocess/`, `tests/`) is formatted with [Air](https://posit-dev.github.io/air/), configured in `air.toml` (150 columns, 2 spaces). From `shiny/`:

```sh
air format .          # rewrite the files
air format --check .  # what CI runs (the "R format" job): fails if any file would change
```

Install Air from its [releases](https://github.com/posit-dev/air/releases) or [editor extension](https://posit-dev.github.io/air/editor-vscode.html); in VS Code or Positron, set it as the R formatter and turn on format on save.

## Tests

`tests/` holds R tests that run inside the two images (no extra R packages: `tests/harness.R` is a small base-R harness). From the repo root:

```sh
docker build -t preprocess-ci shiny/preprocess
docker run --rm -v "$PWD/shiny:/work:ro" --entrypoint Rscript preprocess-ci /work/tests/test-preprocess.R
docker build -t shiny-ci shiny
docker run --rm -v "$PWD/shiny:/work:ro" --entrypoint Rscript shiny-ci /work/tests/test-app.R
```

- `test-preprocess.R` builds small Seurat objects (v5 and v3 assays, with and without `scale.data` or a UMAP/PCA, a metadata column that clashes with a coordinate name), runs `preprocess.R` on them and reads the Parquet back: columns, 0-based indexes, factor level order, sorting, non-zero-only expression, the dense float32 `scale_data`, publishing over an existing folder, and a failed run leaving published data untouched. Takes about a minute.
- `test-app.R` sources `app/app.R` (which defines its helpers and builds the app without running it) and tests the signed viewer context (including a context made by the backend's own signer, so the two formats cannot drift apart), the dataset-folder and tissue-map lookups, the tissue map reader and outline hit testing, the palette and the level ordering.

Not covered: the Shiny `server()` (the plots and pickers) and `preprocess/worker.sh` (the backend's tests run it against a fake script). CI runs both test files (`.github/workflows/ci.yml`).

## Try it

The Shiny port is not published, so `localhost:3838` does not work with a plain `docker compose up`. Go through the app, as users do:

1. `docker compose up` (needs `SHINY_URL` and `SHINY_SECRET`, which compose sets for the backend and the `shiny` service), log in at http://localhost:3000, open a dataset.
2. Click **Generate Plots**. The frontend asks the backend for a viewer ticket and shows the Shiny app in an iframe.
3. The UMAP, colored by the cell labels, is drawn as soon as the viewer loads. Optionally pick genes in **Pick your genes** (searchable, one UMAP panel per gene, needs `genes.parquet` and `expression.parquet`) instead of coloring by the cell labels; **Pick your cell types** keeps only the chosen labels. Clear a picker to undo it.
4. Click **Update plots** inside the iframe to apply the pickers (the pickers, **Group by**, **Split by** and **Label clusters** all wait for the button; only **Chart width** applies right away).

Running the backend outside Docker: add `SHINY_URL=http://localhost:3838` and `SHINY_SECRET=<same as the shiny container>` to `backend-express/.env` and publish the port
(`docker compose run --rm -p 3838:3838 shiny`); without it the viewer answers 503. Shiny alone (dev only, `SHINY_DEV=1` is set in
compose): http://localhost:3838/app/?dataset=<uuid>.

Make Parquet for a dataset by hand (same script the worker runs; the dataset still needs status `READY`, which **Try again** sets):

```sh
docker build -t preprocess shiny/preprocess
docker run --rm -v "$PWD/data:/data" --entrypoint Rscript preprocess /preprocess.R /data/uploads/rds/<uuid>_RDS_v1.rds /data/parquet/<uuid>
```
