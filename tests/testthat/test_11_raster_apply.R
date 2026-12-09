# rasterApply(): fused pixel-op chains, out of core. Every route, block size
# and worker count must give the same pixels as one in-memory block.

.ra_img <- function(H = 37L, W = 53L, nl = 2L, seed = 1L) {
    set.seed(seed)
    r <- terra::rast(nrows = H, ncols = W, nlyrs = nl,
        extent = c(0, W, 0, H), vals = round(runif(H * W * nl) * 1000))
    names(r) <- c("dapi", "cd3", "cd8")[seq_len(nl)]
    r
}

# 3 x 3 box mean, replicated edges (reference implementation on a matrix)
.box3_ref <- function(m) {
    H <- nrow(m); W <- ncol(m)
    p <- m[c(1L, seq_len(H), H), c(1L, seq_len(W), W)]
    out <- m
    for (i in seq_len(H)) for (j in seq_len(W)) {
        out[i, j] <- mean(p[i:(i + 2L), j:(j + 2L)])
    }
    out
}

.box3_op <- function() {
    pixelOp("box3", shape = "neighbourhood", pad = 1L,
        kernel = function(v, ctx) {
            apply(v, 2L, function(col) {
                m <- matrix(col, nrow = ctx$nrow, ncol = ctx$ncol,
                    byrow = TRUE)
                out <- m
                for (i in 2:(ctx$nrow - 1L)) for (j in 2:(ctx$ncol - 1L)) {
                    out[i, j] <- mean(m[(i - 1L):(i + 1L), (j - 1L):(j + 1L)])
                }
                as.vector(t(out))
            })
        })
}

.centre_op <- function() {
    pixelOp("centre",
        stats = list(
            map = function(v, ctx) cbind(colSums(v), nrow(v)),
            reduce = function(parts) {
                s <- Reduce(`+`, parts)
                s[, 1L] / s[, 2L]
            }
        ),
        kernel = function(v, ctx) sweep(v, 2L, ctx$stats))
}

.as_layers <- function(r) {
    lapply(seq_len(terra::nlyr(r)), function(k) terra::as.matrix(r[[k]],
        wide = TRUE))
}

test_that("pixelOp validates and prints", {
    expect_error(pixelOp("x", function(v, ctx) v, pad = 1L), "no halo")
    expect_error(pixelOp("x", function(v, ctx) v, stats = list(map = 1)),
        "stats must be")
    expect_output(show(.box3_op()), "neighbourhood, pad 1")
})

test_that("a neighbourhood op matches the reference on every route", {
    r <- .ra_img()
    ref <- lapply(.as_layers(r), .box3_ref)
    # stream with tiny row blocks (memory_gb forces many blocks)
    s <- rasterApply(r, .box3_op(), memory_gb = 1e-6, route = "stream")
    expect_equal(s$route, "stream")
    expect_equal(.as_layers(s$raster), ref, tolerance = 1e-6)
    expect_equal(names(s$raster), names(r))
    # tiles, sequential, tile edges not aligned with the image
    f <- tempfile(fileext = ".vrt")
    t <- rasterApply(r, .box3_op(), filename = f, tile_size = 8L,
        parallel_params = list(method = "sequential"))
    expect_equal(t$route, "tiles")
    expect_equal(.as_layers(t$raster), ref, tolerance = 1e-6)
    expect_equal(as.vector(terra::ext(t$raster)), as.vector(terra::ext(r)))
    expect_equal(t$range$max, s$range$max)
})

test_that("a chain is fused and its halo is the sum of the pads", {
    r <- .ra_img(nl = 1L)
    chain <- list(.box3_op(), .box3_op())
    # one block holding the whole image is the reference
    one <- .as_layers(rasterApply(r, chain)$raster)[[1L]]
    small <- rasterApply(r, chain, memory_gb = 1e-6)
    tiles <- rasterApply(r, chain, filename = tempfile(fileext = ".vrt"),
        tile_size = 5L, parallel_params = list(method = "sequential"))
    expect_equal(.as_layers(small$raster)[[1L]], one)
    expect_equal(.as_layers(tiles$raster)[[1L]], one)
    # away from the border it is the two ops applied one after another
    ref <- .box3_ref(.box3_ref(.as_layers(r)[[1L]]))
    inner <- 3:(nrow(ref) - 2L)
    innerc <- 3:(ncol(ref) - 2L)
    expect_equal(one[inner, innerc], ref[inner, innerc], tolerance = 1e-6)
})

test_that("a statistics pass sees every pixel once and can be reused", {
    r <- .ra_img()
    mu <- unname(unlist(terra::global(r, "mean")))
    s <- rasterApply(r, .centre_op(), memory_gb = 1e-6)
    expect_equal(unname(s$stats$centre), mu)
    expect_lt(max(abs(unlist(terra::global(s$raster, "mean")))), 1e-4)
    # statistics after a neighbourhood op are of its output
    s2 <- rasterApply(r, list(.box3_op(), .centre_op()), memory_gb = 1e-6)
    box_mu <- vapply(lapply(.as_layers(r), .box3_ref), mean, numeric(1L))
    expect_equal(unname(s2$stats$centre), box_mu)
    # reuse: process another image with the first one's statistics
    r2 <- r * 2
    s3 <- rasterApply(r2, .centre_op(), stats = list(s$stats$centre))
    expect_equal(unname(unlist(terra::global(s3$raster, "mean"))), mu,
        tolerance = 1e-6)
})

test_that("pixelOpLayers runs an op on named layers only", {
    r <- .ra_img(nl = 3L)
    half <- pixelOp("half", function(v, ctx) v / 2)
    s <- rasterApply(r, pixelOpLayers(half, c("cd3", "cd8")))
    v <- terra::values(s$raster)
    v0 <- terra::values(r)
    expect_equal(v[, "dapi"], v0[, "dapi"])
    expect_equal(v[, c("cd3", "cd8")], v0[, c("cd3", "cd8")] / 2)
    expect_error(rasterApply(r, pixelOpLayers(half, "nope")), "no layer")
    # statistics of a restricted op are of its layers
    s2 <- rasterApply(r, pixelOpLayers(.centre_op(), "cd8"))
    expect_length(s2$stats[[1L]], 1L)
})

test_that("integer outputs truncate and clip", {
    r <- terra::rast(nrows = 2, ncols = 2, extent = c(0, 2, 0, 2),
        vals = c(-5, 1.7, 70000, 3))
    s <- rasterApply(r, pixelOp("id", function(v, ctx) v),
        datatype = "INT2U")
    expect_equal(as.vector(terra::values(s$raster)), c(0, 1, 65535, 3))
})

test_that("layers can be selected and renamed by an op", {
    r <- .ra_img(nl = 3L)
    sumop <- pixelOp("sum", function(v, ctx) {
        cbind(total = rowSums(v))
    })
    s <- rasterApply(r, sumop, layers = c("cd3", "cd8"))
    expect_equal(names(s$raster), "total")
    expect_equal(as.vector(terra::values(s$raster)),
        unname(rowSums(terra::values(r)[, c("cd3", "cd8")])))
})

test_that("a flipped file keeps its row order", {
    f <- tempfile(fileext = ".tif")
    m <- matrix(seq_len(20 * 30), nrow = 20, ncol = 30)
    r0 <- terra::rast(m)
    terra::writeRaster(r0, f, overwrite = TRUE)
    rf <- terra::rast(f, noflip = FALSE)
    s <- rasterApply(rf, pixelOp("id", function(v, ctx) v),
        filename = tempfile(fileext = ".vrt"), tile_size = 7L,
        parallel_params = list(method = "sequential"))
    expect_equal(terra::as.matrix(s$raster, wide = TRUE),
        terra::as.matrix(rf, wide = TRUE))
})

test_that("route and filename must agree", {
    r <- .ra_img()
    op <- pixelOp("id", function(v, ctx) v)
    expect_error(rasterApply(r, op, route = "tiles",
        filename = tempfile(fileext = ".tif")), "must end in .vrt")
    expect_error(rasterApply(r, op, route = "stream",
        filename = tempfile(fileext = ".vrt")), "must not end in .vrt")
})

test_that("tiles run in parallel workers, from disk and from memory", {
    skip_on_cran()
    skip_if_not_installed("future")
    r <- .ra_img()
    f <- tempfile(fileext = ".tif")
    terra::writeRaster(r, f)
    rd <- terra::rast(f)
    ref <- rasterApply(r, list(.box3_op(), .centre_op()))
    oplan <- future::plan(future::multisession, workers = 2L)
    on.exit(future::plan(oplan), add = TRUE)
    for (x in list(rd, r)) {
        p <- rasterApply(x, list(.box3_op(), .centre_op()),
            filename = tempfile(fileext = ".vrt"), tile_size = 16L,
            parallel_params = list(method = "future"))
        expect_equal(.as_layers(p$raster), .as_layers(ref$raster),
            tolerance = 1e-6)
        expect_equal(p$stats, ref$stats)
    }
})

test_that("tiles shrink to the memory budget, with the same pixels", {
    r <- .ra_img()
    ref <- lapply(.as_layers(r), .box3_ref)
    b <- .ra_blocks("tiles", 37L, 53L, 2L, tile_size = 1024L, pad = 1L,
        budget = 12^2 * 2 * 8 * 4)
    expect_equal(max(b[, "r1"] - b[, "r0"] + 1L), 10L)
    f <- tempfile(fileext = ".vrt")
    t <- rasterApply(r, .box3_op(), filename = f, memory_gb = 1e-5,
        parallel_params = list(method = "sequential"))
    expect_gt(length(list.files(sub("\\.vrt$", "_tiles", f))), 1L)
    expect_equal(.as_layers(t$raster), ref, tolerance = 1e-6)
})

test_that("a failing kernel closes and removes the stream output", {
    r <- .ra_img()
    f <- tempfile(fileext = ".tif")
    n <- 0L
    bad <- pixelOp("bad", kernel = function(v, ctx) {
        n <<- n + 1L
        if (n > 1L) stop("kernel failed")
        v
    })
    expect_error(rasterApply(r, bad, filename = f, memory_gb = 1e-6),
        "kernel failed")
    expect_false(file.exists(f))
    # the same file name works again
    ok <- rasterApply(r, pixelOp("id", kernel = function(v, ctx) v),
        filename = f)
    expect_equal(.as_layers(ok$raster), .as_layers(r))
})

test_that("pixelOp fields read with $", {
    op <- .box3_op()
    expect_identical(op$name, "box3")
    expect_identical(op$pad, 1L)
})

test_that("route = 'auto' uses tiles only with workers on a large image", {
    r <- terra::rast(nrows = 60, ncols = 50, nlyrs = 2, vals = runif(6000),
        extent = c(0, 50, 0, 60))
    op <- pixelOp("double", kernel = function(v, ctx) v * 2)
    seqp <- list(method = "sequential")
    p <- rasterApply(r, op, parallel_params = seqp, dry_run = TRUE)
    expect_identical(p$route, "stream")
    expect_match(p$reason, "one worker")
    expect_match(p$filename, "\\.tif$")
    expect_false(file.exists(p$filename))
    # more workers, but below the size crossover
    local_mocked_bindings(.ra_workers = function(...) 4L)
    p <- rasterApply(r, op, dry_run = TRUE)
    expect_identical(p$route, "stream")
    expect_match(p$reason, "too small")
    withr::local_options(tilework.tiles_min_px = 1000)
    p <- rasterApply(r, op, dry_run = TRUE, tile_size = 16L)
    expect_identical(p$route, "tiles")
    expect_identical(p$workers, 4L)
    expect_match(p$filename, "\\.vrt$")
    expect_identical(p$n_blocks, 16L)
    # an explicit filename or route always wins
    expect_identical(rasterApply(r, op, filename = tempfile(fileext = ".tif"),
        dry_run = TRUE)$route, "stream")
    expect_identical(rasterApply(r, op, route = "stream",
        dry_run = TRUE)$reason, "requested")
})

test_that("the auto tiles route gives the stream route's values", {
    r <- terra::rast(nrows = 60, ncols = 50, nlyrs = 2, vals = runif(6000),
        extent = c(0, 50, 0, 60))
    op <- pixelOp("plus1", kernel = function(v, ctx) v + 1)
    s <- rasterApply(r, op, parallel_params = list(method = "sequential"))
    local_mocked_bindings(.ra_workers = function(...) 2L)
    withr::local_options(tilework.tiles_min_px = 1000)
    t <- rasterApply(r, op, tile_size = 16L,
        parallel_params = list(method = "sequential"))
    expect_identical(t$route, "tiles")
    expect_equal(terra::values(t$raster), terra::values(s$raster))
})

test_that(".ra_cast truncates in-range doubles and clips the rest", {
    v <- matrix(c(1.7, -0.2, 65535, 2.9), 2, dimnames = list(NULL, c("a", "b")))
    o <- tilework:::.ra_cast(v, "INT2U")
    expect_type(o, "integer")
    expect_identical(o, matrix(c(1L, 0L, 65535L, 2L), 2,
        dimnames = list(NULL, c("a", "b"))))
    w <- matrix(c(-3.5, 1e6, 7.2, 4), 2)
    expect_identical(tilework:::.ra_cast(w, "INT2U"),
        matrix(c(0L, 65535L, 7L, 4L), 2))
    expect_identical(tilework:::.ra_cast(v, "FLT4S"), v)
})

test_that("rasterApply bounds the GDAL cache while it runs, then restores it", {
    old <- terra::gdalCache()
    on.exit(terra::gdalCache(old), add = TRUE)
    terra::gdalCache(2000)
    seen <- NA
    op <- pixelOp("peek", function(v, ctx) {
        seen <<- terra::gdalCache()
        v
    })
    r <- terra::rast(nrows = 10, ncols = 10, vals = 1:100)
    oo <- options(tilework.gdal_cache_mb = 64)
    on.exit(options(oo), add = TRUE)
    rasterApply(r, op, route = "stream")
    expect_equal(seen, 64)
    expect_equal(terra::gdalCache(), 2000)
    expect_identical(tilework:::.ra_range(c(3L, NA, 1L)), c(1, 3))
    expect_identical(tilework:::.ra_range(c(2.5, 1)), c(1, 2.5))
})

test_that("rasterApply decodes with GDAL threads unless set, and writes band-interleaved", {
    skip_if(nzchar(terra::getGDALconfig("GDAL_NUM_THREADS")[[1L]]))
    seen <- NA
    op <- pixelOp("peek", function(v, ctx) {
        seen <<- terra::getGDALconfig("GDAL_NUM_THREADS")[[1L]]
        v
    })
    r <- terra::rast(nrows = 10, ncols = 10, nlyrs = 2, vals = 1:200)
    f <- tempfile(fileext = ".tif")
    rasterApply(r, op, filename = f, route = "stream")
    expect_identical(seen, "ALL_CPUS")
    expect_identical(terra::getGDALconfig("GDAL_NUM_THREADS")[[1L]], "")
    expect_true(any(grepl("INTERLEAVE=BAND", terra::describe(f))))
})

# ---- I/O plan: read mode, alignment, route by layout ------------------------

.ra_write_layout <- function(interleave, nr = 600, nc = 300, nl = 3,
    block = 128) {
    r <- terra::rast(nrows = nr, ncols = nc, nlyrs = nl,
        extent = c(0, nc, 0, nr))
    set.seed(3)
    terra::values(r) <- sample(0:4000, nr * nc * nl, TRUE)
    names(r) <- paste0("l", seq_len(nl))
    f <- tempfile(fileext = ".tif")
    terra::writeRaster(r, f, datatype = "INT2U", NAflag = NA,
        gdal = c("TILED=YES", sprintf("BLOCKXSIZE=%d", block),
            sprintf("BLOCKYSIZE=%d", block), paste0("INTERLEAVE=", interleave)))
    terra::rast(f)
}

test_that("read mode follows the file's interleave; values do not", {
    op <- pixelOp("plus", function(v, ctx) v + 1L)
    band <- .ra_write_layout("BAND")
    pix <- .ra_write_layout("PIXEL")
    expect_identical(rasterApply(band, op, dry_run = TRUE)$io$read, "layers")
    expect_identical(rasterApply(pix, op, dry_run = TRUE)$io$read, "block")
    mem <- terra::rast(nrows = 5, ncols = 5, nlyrs = 2, vals = 1:50)
    expect_identical(rasterApply(mem, op, dry_run = TRUE)$io$read, "block")
    a <- rasterApply(pix, op, datatype = "INT2U", read = "layers")$raster
    b <- rasterApply(pix, op, datatype = "INT2U", read = "block")$raster
    expect_identical(terra::values(a), terra::values(b))
    expect_equal(as.numeric(terra::values(a)),
        as.numeric(terra::values(pix)) + 1)
})

test_that("stream blocks are whole multiples of the source tile height", {
    band <- .ra_write_layout("BAND", nr = 1000, nc = 200, nl = 2, block = 128)
    op <- pixelOp("id", function(v, ctx) v)
    # ~300 rows fit: aligned down to 256
    gb <- 300 * 200 * 2 * 32 / 2^30
    d <- rasterApply(band, op, memory_gb = gb, route = "stream",
        dry_run = TRUE)
    expect_identical(unname(d$block[["rows"]]) %% 128, 0)
    expect_identical(d$io$source_tile_rows, 128L)
})

test_that("auto takes tiles when a stream run's cache would not fit", {
    band <- .ra_write_layout("BAND", nr = 1000, nc = 2000, nl = 3,
        block = 512)
    op <- pixelOp("id", function(v, ctx) v)
    d <- rasterApply(band, op, memory_gb = 0.005, dry_run = TRUE)
    expect_identical(d$route, "tiles")
    expect_match(d$reason, "GDAL cache")
    d2 <- rasterApply(band, op, memory_gb = 1, dry_run = TRUE)
    expect_identical(d2$route, "stream")
    expect_gte(d2$io$cache_mb, 512)
    # tiles and stream give the same values
    a <- rasterApply(band, op, datatype = "INT2U", memory_gb = 0.005)$raster
    b <- rasterApply(band, op, datatype = "INT2U", route = "stream")$raster
    expect_identical(terra::values(a), terra::values(b))
})

test_that("tile workers share the threads; NUM_THREADS added unless given", {
    expect_identical(tilework:::.ra_threads("tiles", 1L), "ALL_CPUS")
    n <- parallel::detectCores(logical = TRUE)
    expect_identical(tilework:::.ra_threads("tiles", 4L),
        as.character(max(1L, n %/% 4L)))
    op <- pixelOp("id", function(v, ctx) v)
    r <- terra::rast(nrows = 5, ncols = 5, vals = 1:25)
    d <- rasterApply(r, op, dry_run = TRUE, gdal = c("NUM_THREADS=2"))
    expect_identical(sum(grepl("NUM_THREADS", d$io$gdal)), 1L)
})
