# Benchmark: window-per-block tile cutting vs per-tile reads.
#
#   Rscript dev/bench_window_tiles.R [mode] [n_per_tile]
#
# mode: "all" (default) times both paths in one process; "window" or
# "pertile" runs one path only, for peak memory with
#   /usr/bin/time -l Rscript dev/bench_window_tiles.R window   (macOS)
#   /usr/bin/time -v Rscript dev/bench_window_tiles.R window   (Linux)
#
# Synthetic data: a 5000 x 5000 x 3 INT1U GeoTIFF (written once to tempdir),
# 10,000 random centres, 449 px tiles (TILEWORK_BENCH_TILE to change),
# batches of 64, blocks of 2048 px.
# The per-tile path is timed on the first `n_per_tile` tiles (default 1000)
# and reported per tile. Run from the package root (uses devtools::load_all)
# or with tilework installed (set TILEWORK_INSTALLED=true). Set
# TILEWORK_BENCH_TIF to a path to keep the synthetic GeoTIFF between runs.

args <- commandArgs(trailingOnly = TRUE)
mode <- if (length(args) >= 1L) args[[1L]] else "all"
n_per_tile <- if (length(args) >= 2L) as.integer(args[[2L]]) else 1000L

if (identical(Sys.getenv("TILEWORK_INSTALLED"), "true")) {
    library(tilework)
} else {
    suppressMessages(devtools::load_all(".", quiet = TRUE))
}

n_px <- 5000L
n_tiles <- 10000L
tile_px <- as.integer(Sys.getenv("TILEWORK_BENCH_TILE", "449"))
batch <- 64L
block <- 2048L

f <- Sys.getenv("TILEWORK_BENCH_TIF",
    file.path(tempdir(), "tilework_bench_5000x5000x3.tif"))
if (!file.exists(f)) {
    set.seed(1)
    r0 <- terra::rast(nrows = n_px, ncols = n_px, nlyrs = 3,
        extent = c(0, n_px, 0, n_px))
    terra::values(r0) <- sample.int(255L, n_px * n_px * 3L, replace = TRUE)
    terra::writeRaster(r0, f, datatype = "INT1U", overwrite = TRUE)
    rm(r0)
    invisible(gc())
}
r <- terra::rast(f)

set.seed(2)
tp <- pointTilePlan(input = "spatial", output = "pixel")
tp$coords <- cbind(runif(n_tiles, 0, n_px), runif(n_tiles, 0, n_px))
tp$width <- tile_px
tp$height <- tile_px

# batches of a group's tile indices
.batches <- function(idx) split(idx, ceiling(seq_along(idx) / batch))

run_window <- function() {
    b <- tileBounds(tp, raster = r)
    tg <- blockGroup(tp, block = block, raster = r)
    wb <- groupBounds(tg, raster = r)
    chk <- 0
    for (g in seq_along(tg@groups)) {
        win <- getBoundedData(r, wb[g, ], extend = TRUE, fill = 255,
            as = "array")
        for (idx in .batches(tg@groups[[g]])) {
            tiles <- cutTiles(win, wb[g, ], b[idx, , drop = FALSE])
            chk <- chk + tiles[1L, 1L, 1L, 1L]
        }
        rm(win)
    }
    chk
}

run_pertile <- function(n) {
    chk <- 0
    for (idx in .batches(seq_len(n))) {
        tl <- getTile(r, tp, i = idx, extend = TRUE, fill = 255)
        tiles <- lapply(tl, terra::as.array)
        chk <- chk + tiles[[1L]][1L, 1L, 1L]
    }
    chk
}

report <- function(label, secs, n) {
    cat(sprintf("%-8s %6d tiles  %8.2f s  %7.3f ms/tile\n",
        label, n, secs, 1000 * secs / n))
}

if (mode %in% c("all", "window")) {
    t_w <- system.time(run_window())[["elapsed"]]
    report("window", t_w, n_tiles)
}
if (mode %in% c("all", "pertile")) {
    t_p <- system.time(run_pertile(n_per_tile))[["elapsed"]]
    report("pertile", t_p, n_per_tile)
}
