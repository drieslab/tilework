#' @include classes.R
#' @include parallel.R
NULL

# rasterApply ####
#
# Raster in -> raster out, out of core. An op (pixelOp) is a kernel that maps
# one block of pixels (pixels x layers) to another, plus what the engine must
# supply it: a halo for neighbourhood ops and an optional global statistics
# pass. rasterApply() runs an ordered chain of ops FUSED: every block is read
# once, passed through the whole chain and written once.
#
# Two routes, identical pixels:
#   "stream" -- full-width row blocks streamed into one GeoTIFF, in-process.
#   "tiles"  -- square tiles, one GeoTIFF per tile plus a VRT; tiles are
#               divided among workers through `parallel_params`.
# Memory is bounded by the block size, never by the image.
#
# Edges: every block is handed to the chain with a full halo on all four
# sides. Where the halo falls outside the image the border pixels are
# replicated, so a neighbourhood op cannot tell a tile edge from a block edge
# and tiled == untiled by construction.
#
# Ported from the mifr prototype's pixel-op engine (drieslab), which
# validated it against its Python reference pipeline.

# pixelOp ####

setClass("pixelOp",
    slots = list(
        name = "character",
        kernel = "function",
        shape = "character",
        pad = "integer",
        stats = "list",
        params = "list",
        mem = "numeric"
    )
)

#' @name pixelOp
#' @title Define a Pixel Operation
#' @family raster processing
#' @description
#' A pixel operation for [rasterApply()]: a kernel that maps one block of
#' pixels to another, plus what the engine must supply to it.
#' @param name character. Short identifier, used in messages and as the name
#'   of the reduced statistics.
#' @param kernel `function(v, ctx)`. `v` is a `pixels x layers` matrix of one
#'   block in row-major pixel order (terra's), halo included. `ctx` is a list
#'   with `nrow`, `ncol` (block dims, halo included), `pad` (the halo on each
#'   side), `r0`, `r1`, `c0`, `c1` (the block's halo-free core as 1-based
#'   image rows and columns), `H`, `W` (the image dims), `names` (input layer
#'   names), `i` (block index), `params` (this op's `params`) and `stats`
#'   (its reduced statistics, or `NULL`). Returns a `pixels x n_out` matrix;
#'   its column names, if any, name the output layers.
#' @param shape `"pixel"` (an output pixel depends only on the same input
#'   pixel) or `"neighbourhood"` (it depends on pixels up to `pad` away).
#' @param pad integer. Halo in pixels a neighbourhood kernel needs on every
#'   side.
#' @param stats optional global pre-pass,
#'   `list(map = function(v, ctx), reduce = function(parts))`. `map` sees each
#'   block WITHOUT its halo, so every pixel is counted once; `reduce` merges
#'   the per-block results (in block order) into what the kernel receives as
#'   `ctx$stats`.
#' @param params list. Parameters handed to the kernel as `ctx$params`.
#' @param mem numeric. The kernel's working memory relative to a kernel that
#'   holds a few copies of its block. Blocks shrink by the largest `mem` in a
#'   chain so peak memory still follows `memory_gb`.
#' @returns A `pixelOp`.
#' @seealso [rasterApply()], [pixelOpLayers()]
#' @examples
#' # scale every pixel
#' double_it <- pixelOp("double", function(v, ctx) v * 2)
#'
#' # 3 x 3 box mean: a neighbourhood op with a halo of 1
#' box3 <- pixelOp("box3", shape = "neighbourhood", pad = 1L,
#'     kernel = function(v, ctx) {
#'         apply(v, 2L, function(col) {
#'             m <- matrix(col, nrow = ctx$nrow, ncol = ctx$ncol,
#'                 byrow = TRUE)
#'             out <- m
#'             for (i in 2:(ctx$nrow - 1L)) for (j in 2:(ctx$ncol - 1L)) {
#'                 out[i, j] <- mean(m[(i - 1):(i + 1), (j - 1):(j + 1)])
#'             }
#'             as.vector(t(out))
#'         })
#'     })
#'
#' # subtract the global mean: a statistics pass
#' centre <- pixelOp("centre",
#'     stats = list(
#'         map = function(v, ctx) cbind(colSums(v), nrow(v)),
#'         reduce = function(parts) {
#'             s <- Reduce(`+`, parts)
#'             s[, 1L] / s[, 2L]
#'         }
#'     ),
#'     kernel = function(v, ctx) sweep(v, 2L, ctx$stats)
#' )
#' centre
#' @export
pixelOp <- function(name, kernel, shape = c("pixel", "neighbourhood"),
    pad = 0L, stats = NULL, params = list(), mem = 1) {
    shape <- match.arg(shape)
    checkmate::assert_string(name)
    checkmate::assert_function(kernel)
    checkmate::assert_int(pad, lower = 0L)
    checkmate::assert_list(params)
    checkmate::assert_number(mem, lower = 0, finite = TRUE)
    if (identical(shape, "pixel") && pad > 0L) {
        stop("[pixelOp] a pixel op has no halo; use ",
            "shape = \"neighbourhood\" for pad > 0", call. = FALSE)
    }
    if (!is.null(stats) &&
            !(is.function(stats$map) && is.function(stats$reduce))) {
        stop("[pixelOp] stats must be ",
            "list(map = function(v, ctx), reduce = function(parts))",
            call. = FALSE)
    }
    methods::new("pixelOp",
        name = name, kernel = kernel, shape = shape,
        pad = as.integer(pad), stats = stats %||% list(),
        params = params, mem = mem
    )
}

#' @rdname pixelOp
#' @param x a `pixelOp`
#' @param name field: `name`, `kernel`, `shape`, `pad`, `stats`, `params`
#'   or `mem`
#' @export
setMethod("$", signature("pixelOp"), function(x, name) {
    methods::slot(x, name)
})

#' @rdname pixelOp
#' @param object a `pixelOp`
#' @export
setMethod("show", signature("pixelOp"), function(object) {
    cat(sprintf("<pixelOp %s: %s%s%s%s>\n", object@name, object@shape,
        if (object@pad > 0L) sprintf(", pad %d", object@pad) else "",
        if (length(object@stats)) ", global stats pass" else "",
        if (!identical(object@mem, 1)) sprintf(", mem x%g", object@mem)
        else ""))
    invisible(object)
})

#' @name pixelOpLayers
#' @title Restrict a Pixel Operation to Some Layers
#' @family raster processing
#' @description
#' The wrapped op runs on the named layers only (its statistics too) and
#' every other layer passes through unchanged, so for example a background
#' filter can run on two markers of a 30-channel stack. The op must keep its
#' layer count.
#' @param op a [pixelOp()].
#' @param layers character. Names of the layers to apply it to.
#' @returns A `pixelOp` with the same shape, halo and `mem`.
#' @examples
#' half <- pixelOp("half", function(v, ctx) v / 2)
#' pixelOpLayers(half, c("CD3", "CD8"))
#' @export
pixelOpLayers <- function(op, layers) {
    checkmate::assert_class(op, "pixelOp")
    checkmate::assert_character(layers, min.len = 1L, any.missing = FALSE)
    inner <- op
    pick <- function(ctx) {
        i <- match(layers, ctx$names)
        if (anyNA(i)) {
            stop(sprintf("[pixelOp %s] no layer named %s (layers: %s)",
                inner@name, paste(layers[is.na(i)], collapse = ", "),
                paste(ctx$names, collapse = ", ")), call. = FALSE)
        }
        i
    }
    sub_ctx <- function(ctx, i) {
        ctx$names <- ctx$names[i]
        ctx$params <- inner@params
        ctx
    }
    stats <- if (length(inner@stats)) {
        list(
            map = function(v, ctx) {
                i <- pick(ctx)
                inner@stats$map(v[, i, drop = FALSE], sub_ctx(ctx, i))
            },
            reduce = inner@stats$reduce
        )
    }
    pixelOp(
        sprintf("%s[%s]", inner@name, paste(layers, collapse = ",")),
        shape = inner@shape, pad = inner@pad, stats = stats,
        mem = inner@mem,
        params = list(op = inner@name, layers = layers,
            op_params = inner@params),
        kernel = function(v, ctx) {
            i <- pick(ctx)
            sctx <- sub_ctx(ctx, i)
            sctx$stats <- ctx$stats
            out <- inner@kernel(v[, i, drop = FALSE], sctx)
            if (!is.matrix(out) || ncol(out) != length(i)) {
                stop(sprintf(paste("[pixelOp %s] must keep its layer count",
                    "to run on some layers"), inner@name), call. = FALSE)
            }
            if (is.integer(v) && !is.integer(out)) storage.mode(v) <- "double"
            v[, i] <- out
            v
        }
    )
}


# rasterApply ####

#' @name rasterApply
#' @title Apply Pixel Operations to a Raster, Out of Core
#' @family raster processing
#' @description
#' Run a chain of [pixelOp()]s over a raster and write the result to disk.
#' The chain is fused: each block is read once, passed through every op and
#' written once. Memory is bounded by the block size, not the image.
#'
#' Every block gets a halo of the summed `pad` of the chain on all four
#' sides; outside the image the border pixels are replicated. Results do not
#' depend on the route, the block size or the number of workers.
#'
#' @section I/O:
#' How a raster is best read and written depends on its file, so
#' `rasterApply()` looks first (all choices are in `dry_run`'s `io`):
#' * read mode, see `read`.
#' * stream blocks are whole multiples of the source's tile height, so no
#'   tile is decoded twice. When one row of the source's tiles does not fit
#'   `memory_gb` (wide images), `route = "auto"` takes the tiles route.
#' * threads: decoding (`GDAL_NUM_THREADS`, unless set) and compression
#'   (`NUM_THREADS`) use `getOption("tilework.gdal_threads", "ALL_CPUS")`
#'   in one process; on the tiles route the workers share the CPUs.
#'   `NULL` leaves GDAL's settings.
#' * GDAL's block cache (default 5% of RAM per process) is set to
#'   `getOption("tilework.gdal_cache_mb", 512)` MB while it runs, in every
#'   worker, and raised on the stream route to hold one row of output tiles
#'   (GDAL keeps partial tiles until they are complete). `NULL` leaves it.
#'
#' Ops with a `stats` pass get one extra read of the image each (running the
#' part of the chain before them), so their statistics are of their actual
#' input. Pass `stats` from an earlier call to reuse them instead, for
#' example to process a second image exactly like the first.
#' @param x `SpatRaster` or path to a raster file.
#' @param ops a [pixelOp()] or a list of them, applied in order.
#' @param filename character. Output file. `.vrt` selects the `"tiles"` route
#'   (tiles are written to a `<name>_tiles/` folder beside it), anything else
#'   one GeoTIFF. Default a temporary file: a `.vrt` when the route is
#'   `"tiles"`, else a `.tif`.
#' @param layers integer or character. Layers of `x` to read (default all).
#' @param route `"auto"`, `"stream"` or `"tiles"`. Only `"tiles"` runs in
#'   parallel. `"auto"` follows the `filename` extension when one is given;
#'   without a `filename` it chooses `"tiles"` when there is more than one
#'   parallel worker ([parallel_params]) and the image has at least
#'   `getOption("tilework.tiles_min_px", 15e6)` pixels per layer, else
#'   `"stream"`. Both routes give the same values and both keep memory
#'   within `memory_gb`; tiles only pay off when they run in parallel (on
#'   one worker they add per-tile overhead, about 40% on an 8192^2 image).
#' @param datatype character. Output GDAL datatype as in
#'   [terra::writeRaster()]. Integer types truncate toward zero and clip to
#'   the type's range.
#' @param tile_size integer. Tile edge for the `"tiles"` route; smaller when
#'   a tile with its halo would not fit `memory_gb`.
#' @param memory_gb numeric. Memory budget for a block: row blocks of the
#'   `"stream"` route are sized to it, and tiles of the `"tiles"` route
#'   (per worker) are kept within it. Default
#'   `getOption("tilework.memory_gb", 1)`: on a 33-layer 8192 x 8192 image
#'   1 GB peaked at 1.1 GB for the whole process and 4 GB at 3.8 GB, 7%
#'   faster.
#' @param gdal character. GDAL creation options for the GeoTIFF(s). The
#'   default stores each layer separately (`INTERLEAVE=BAND`), so a later
#'   read of some layers does not decompress all of them; for an RGB image
#'   meant for other viewers, pass `INTERLEAVE=PIXEL`. `NUM_THREADS` is
#'   added unless given (see Details: I/O).
#' @param read `"auto"`, `"layers"` or `"block"`. How blocks are read:
#'   one layer at a time (memory of one layer's read, best when layers are
#'   stored apart) or all layers in one read (best when layers share each
#'   tile, e.g. pixel-interleaved RGB). `"auto"` decides from the file.
#' @param stats optional list with the reduced statistics of each op, as
#'   returned by an earlier call. Ops with a non-`NULL` entry skip their
#'   statistics pass.
#' @param parallel_params named list. See [parallel_params]. Used by the
#'   `"tiles"` route.
#' @param overwrite logical. Overwrite `filename`.
#' @param dry_run logical. Return the plan (route, workers, pixels, number
#'   of blocks and their size, the reason for the route, the output file)
#'   without reading or writing anything.
#' @returns A list with
#'   * `raster`: the output, a file-backed `SpatRaster`
#'   * `stats`: the reduced statistics of each op, by op name (`NULL` for ops
#'     without a statistics pass)
#'   * `range`: data.frame of the output's per-layer `min` and `max`
#'   * `route`: the route used
#'
#'   With `dry_run = TRUE`, a list with `route`, `reason`, `workers`,
#'   `pixels`, `n_blocks`, `block` (rows x columns of the largest block),
#'   `filename` and `io` (read mode and why, the source's tile height,
#'   threads, cache in MB and the GDAL creation options).
#' @seealso [pixelOp()], [pixelOpLayers()]
#' @examples
#' r <- terra::rast(nrows = 50, ncols = 40, nlyrs = 2,
#'     vals = runif(4000), extent = c(0, 40, 0, 50))
#' names(r) <- c("a", "b")
#' centre <- pixelOp("centre",
#'     stats = list(
#'         map = function(v, ctx) cbind(colSums(v), nrow(v)),
#'         reduce = function(parts) {
#'             s <- Reduce(`+`, parts)
#'             s[, 1L] / s[, 2L]
#'         }
#'     ),
#'     kernel = function(v, ctx) sweep(v, 2L, ctx$stats)
#' )
#' res <- rasterApply(r, centre)
#' res$stats$centre
#' terra::global(res$raster, "mean")
#' @export
rasterApply <- function(x, ops, filename = NULL, layers = NULL,
    route = c("auto", "stream", "tiles"), datatype = "FLT4S",
    tile_size = 1024L, memory_gb = getOption("tilework.memory_gb", 1),
    gdal = c("COMPRESS=DEFLATE", "TILED=YES", "BLOCKXSIZE=512",
        "BLOCKYSIZE=512", "INTERLEAVE=BAND", "BIGTIFF=IF_SAFER"),
    stats = NULL, parallel_params = list(), overwrite = TRUE,
    read = c("auto", "layers", "block"), dry_run = FALSE) {
    route <- match.arg(route)
    read <- match.arg(read)
    checkmate::assert_flag(dry_run)
    if (methods::is(ops, "pixelOp")) ops <- list(ops)
    if (!length(ops) ||
            !all(vapply(ops, methods::is, logical(1L), "pixelOp"))) {
        stop("[rasterApply] ops must be a pixelOp or a list of them",
            call. = FALSE)
    }
    checkmate::assert_string(datatype)
    checkmate::assert_int(tile_size, lower = 1L)
    checkmate::assert_number(memory_gb, lower = 0)
    checkmate::assert_list(parallel_params)
    if (!is.null(stats)) checkmate::assert_list(stats, len = length(ops))
    if (is.character(x)) {
        .assert_terra_source(x)
        x <- terra::rast(x, noflip = TRUE)
    }
    checkmate::assert_class(x, "SpatRaster")
    if (!is.null(layers)) x <- x[[layers]]

    workers <- .ra_workers(parallel_params)
    H <- terra::nrow(x)
    W <- terra::ncol(x)
    pad <- sum(vapply(ops, function(op) op@pad, integer(1L)))
    mem <- max(vapply(ops, function(op) op@mem, numeric(1L)))
    budget <- memory_gb * 2^30 / mem
    layout <- .ra_layout(x)
    unit <- .ra_src_block_rows(layout)
    # cache a stream run needs; it fits when within memory_gb
    s_blocks <- .ra_blocks("stream", H, W, terra::nlyr(x), tile_size, pad,
        budget = budget, unit = unit)
    cache_need <- .ra_stream_cache_mb(layout, s_blocks, unit, H, W,
        terra::nlyr(x), datatype, gdal)
    row_fits <- cache_need <= memory_gb * 1024
    reason <- "requested"
    if (route == "auto") {
        auto <- .ra_auto_route(filename, workers, as.numeric(H) * W,
            row_fits = row_fits)
        route <- auto$route
        reason <- auto$reason
    }
    filename <- filename %||% tempfile(fileext = if (route == "tiles") {
        ".vrt"
    } else {
        ".tif"
    })
    checkmate::assert_string(filename)
    is_vrt <- grepl("\\.vrt$", filename, ignore.case = TRUE)
    if (route == "tiles" && !is_vrt) {
        stop("[rasterApply] the \"tiles\" route writes a VRT: ",
            "`filename` must end in .vrt", call. = FALSE)
    }
    if (route == "stream" && is_vrt) {
        stop("[rasterApply] the \"stream\" route writes one GeoTIFF: ",
            "`filename` must not end in .vrt", call. = FALSE)
    }
    if (file.exists(filename) && !overwrite) {
        stop("[rasterApply] ", filename, " exists; use overwrite = TRUE",
            call. = FALSE)
    }

    blocks <- .ra_blocks(route, H, W, terra::nlyr(x), tile_size, pad,
        budget = budget, unit = unit)
    io <- .ra_io_plan(x, route, workers, layout, read, blocks, datatype,
        gdal, W, cache_need)
    gdal <- io$gdal
    if (dry_run) {
        return(list(route = route, reason = reason, workers = workers,
            pixels = as.numeric(H) * W, n_blocks = nrow(blocks),
            block = c(rows = max(blocks[, "r1"] - blocks[, "r0"] + 1L),
                cols = max(blocks[, "c1"] - blocks[, "c0"] + 1L)),
            filename = filename, io = io[c("read", "read_reason",
                "source_tile_rows", "threads", "cache_mb", "gdal")]))
    }
    # block cache and threaded decoding for every pass below (this process)
    .ra_gdal_cache(io$cache_mb)
    .ra_gdal_threads(io$threads)
    attr(blocks, "io") <- io
    parallel <- route == "tiles"
    src <- if (parallel) rasterSpec(x) else NULL
    geom <- .ra_geom(x)

    # one pass per op that wants global statistics, each running the chain
    # prefix before it, so op k's statistics are of op k's actual input
    stats_out <- vector("list", length(ops))
    for (k in seq_along(ops)) {
        if (!length(ops[[k]]@stats)) next
        if (!is.null(stats[[k]])) {
            stats_out[k] <- list(stats[[k]])
            next
        }
        prefix <- ops[seq_len(k - 1L)]
        prefix_stats <- stats_out[seq_len(k - 1L)]
        op <- ops[[k]]
        parts <- .ra_run_blocks(x, src, blocks, parallel, parallel_params,
            function(v, ctx, core) {
                v <- .ra_run_chain(prefix, prefix_stats, v, ctx)$v
                cctx <- .ra_core_ctx(ctx, core)
                cctx$params <- op@params
                op@stats$map(.ra_crop(v, core), cctx)
            })
        stats_out[k] <- list(op@stats$reduce(parts))
    }

    dir.create(dirname(filename), recursive = TRUE, showWarnings = FALSE)
    proc <- .ra_process_block(ops, stats_out, datatype)
    res <- if (route == "tiles") {
        .ra_write_tiles(x, src, blocks, proc, filename, datatype, gdal,
            geom, parallel_params)
    } else {
        .ra_write_stream(x, blocks, proc, filename, datatype, gdal)
    }
    names(stats_out) <- vapply(ops, function(op) op@name, character(1L))
    list(
        raster = res$raster,
        stats = stats_out,
        range = data.frame(
            layer = names(res$raster), min = res$min, max = res$max
        ),
        route = route
    )
}


# * internals ####

# * I/O plan ####
#
# How a raster is best read and written depends on how its file stores the
# pixels, so rasterApply() looks before it reads:
# * read: "layers" (one layer at a time; terra's multi-layer readValues()
#   holds a double copy of every layer, ~13x an integer block) when each
#   layer is stored apart (one band per file or page, INTERLEAVE=BAND);
#   "block" (all layers in one read) when layers share each tile
#   (INTERLEAVE=PIXEL, e.g. RGB), where a per-layer read decodes every tile
#   once per layer, and for in-memory rasters.
# * blocks: stream blocks are whole multiples of the source's tile height,
#   so no tile is decoded twice. When one row of tiles does not fit
#   memory_gb (wide images), "auto" takes the tiles route, which writes
#   each output tile whole instead of holding a row of partial ones.
# * threads: decoding (GDAL_NUM_THREADS) and DEFLATE (NUM_THREADS) use
#   tilework.gdal_threads (all CPUs) in one process; tile workers share the
#   CPUs.
# * cache: GDAL's block cache is bounded to tilework.gdal_cache_mb, raised
#   to hold one row of output tiles when a stream write needs that.
# Every choice is in dry_run's `io` and can be overridden (`read`, `gdal`,
# options).

# GDAL layout of each file behind `x`: tile size, bands, interleave, bytes
# per value. NULL for an in-memory raster.
.ra_layout <- function(x) {
    f <- unique(terra::sources(x))
    f <- f[nzchar(f)]
    if (!length(f)) return(NULL)
    lapply(f, function(file) {
        d <- tryCatch(suppressWarnings(terra::describe(file)),
            error = function(e) character(0L))
        blk <- regmatches(d, regexpr("Block=[0-9]+x[0-9]+", d))
        blk <- if (length(blk)) {
            as.integer(strsplit(sub("Block=", "", blk[[1L]]), "x")[[1L]])
        } else {
            c(NA_integer_, NA_integer_)
        }
        il <- regmatches(d, regexpr("INTERLEAVE=[A-Z]+", d))
        if (grepl("\\.vrt$", file, ignore.case = TRUE)) {
            # a VRT reports its own 128-px blocks: use its sources'
            v <- .ra_vrt_sources(file)
            if (!is.na(v$block_rows)) blk <- c(v$block_cols, v$block_rows)
            il <- v$interleave
        }
        ty <- regmatches(d, regexpr("Type=[A-Za-z0-9]+", d))
        ty <- if (length(ty)) sub("Type=", "", ty[[1L]]) else ""
        list(file = file,
            bytes = switch(ty, Byte = , Int8 = 1, UInt16 = , Int16 = 2,
                UInt32 = , Int32 = , Float32 = 4, Float64 = 8, 4),
            bands = sum(grepl("^Band [0-9]+ ", d)),
            block_cols = blk[[1L]], block_rows = blk[[2L]],
            interleave = if (length(il)) sub("INTERLEAVE=", "", il[[1L]]) else
                NA_character_)
    })
}

# Tile size and interleave of the files behind a VRT (the first source
# file's layout; GTIFF_DIR pages and single-band files store layers apart).
.ra_vrt_sources <- function(file) {
    x <- tryCatch(readLines(file, warn = FALSE), error = function(e) "")
    x <- paste(x, collapse = "\n")
    num <- function(tag) {
        m <- regmatches(x, gregexpr(paste0(tag, '="[0-9]+"'), x))[[1L]]
        if (!length(m)) return(NA_integer_)
        max(as.integer(gsub("[^0-9]", "", m)))
    }
    src <- regmatches(x, gregexpr("<SourceFilename[^>]*>[^<]+", x))[[1L]]
    src <- unique(sub("^<SourceFilename[^>]*>", "", src))
    il <- NA_character_
    if (length(src)) {
        f1 <- src[[1L]]
        if (grepl("^GTIFF_DIR:", f1)) {
            il <- "BAND"
        } else {
            if (!grepl("^/", f1)) f1 <- file.path(dirname(file), f1)
            d <- tryCatch(suppressWarnings(terra::describe(f1)),
                error = function(e) character(0L))
            m <- regmatches(d, regexpr("INTERLEAVE=[A-Z]+", d))
            nb <- sum(grepl("^Band [0-9]+ ", d))
            il <- if (nb == 1L) "BAND" else if (length(m)) {
                sub("INTERLEAVE=", "", m[[1L]])
            } else {
                NA_character_
            }
        }
    }
    list(block_rows = num("BlockYSize"), block_cols = num("BlockXSize"),
        interleave = il)
}

# read mode: "layers" or "block", and why
.ra_read_mode <- function(layout, read) {
    if (read != "auto") return(list(mode = read, reason = "requested"))
    if (is.null(layout)) {
        return(list(mode = "block", reason = "in memory"))
    }
    apart <- vapply(layout, function(l) {
        l$bands <= 1L || identical(l$interleave, "BAND")
    }, logical(1L))
    if (all(apart)) {
        return(list(mode = "layers",
            reason = "each layer stored apart (band-interleaved or one per file)"))
    }
    il <- unique(vapply(layout[!apart], function(l) l$interleave %|na|%
        "unknown", character(1L)))
    list(mode = "block", reason = sprintf(
        "layers share tiles (interleave %s): one read per block",
        paste(il, collapse = "/")))
}

`%|na|%` <- function(a, b) if (length(a) != 1L || is.na(a)) b else a

# tile height of the sources (rows a stream block should be a multiple of)
.ra_src_block_rows <- function(layout) {
    if (is.null(layout)) return(1L)
    r <- vapply(layout, function(l) l$block_rows %|na|% 1L, integer(1L))
    max(1L, r)
}

.ra_gdal_opt <- function(gdal, key) {
    m <- grep(paste0("^", key, "="), gdal, value = TRUE, ignore.case = TRUE)
    if (length(m)) sub("^[^=]*=", "", m[[1L]]) else NULL
}

.ra_bytes <- function(datatype) {
    switch(toupper(datatype), INT1U = , INT1S = 1, INT2U = , INT2S = 2,
        INT4U = , INT4S = , FLT4S = 4, FLT8S = 8, 4)
}

# threads per process: all CPUs in one, shared among tile workers
.ra_threads <- function(route, workers) {
    t <- getOption("tilework.gdal_threads", "ALL_CPUS")
    if (is.null(t)) return(NULL)
    if (route == "tiles" && workers > 1L) {
        n <- if (identical(toupper(t), "ALL_CPUS")) {
            parallel::detectCores(logical = TRUE)
        } else {
            as.integer(t)
        }
        return(as.character(max(1L, n %/% workers)))
    }
    as.character(t)
}

# GDAL cache (MB) a stream run needs so that no tile is decoded or written
# twice: GDAL holds a row of output tiles until rows of later writes
# complete it, and, when blocks are not whole multiples of the source's
# tile height, a row of source tiles (every layer) that the next block
# reads again.
.ra_stream_cache_mb <- function(layout, blocks, unit, H, W, nlyr, datatype,
    gdal) {
    rows <- blocks[, "r1"] - blocks[, "r0"] + 1L
    aligned <- unit <= 1L || all(rows[-length(rows)] %% unit == 0L)
    src_bytes <- if (is.null(layout)) 0 else
        max(vapply(layout, `[[`, numeric(1L), "bytes"))
    read_need <- if (aligned) 0 else as.numeric(W) * unit * nlyr * src_bytes
    out_rows <- as.integer(.ra_gdal_opt(gdal, "BLOCKYSIZE") %||% 1L)
    write_need <- as.numeric(W) * min(out_rows, H) * nlyr *
        .ra_bytes(datatype)
    ceiling(1.25 * (read_need + write_need) / 2^20)
}

# The I/O settings for one run (see "I/O plan" above).
.ra_io_plan <- function(x, route, workers, layout, read, blocks, datatype,
    gdal, W, cache_need) {
    rm <- .ra_read_mode(layout, read)
    threads <- .ra_threads(route, workers)
    if (!is.null(threads) && is.null(.ra_gdal_opt(gdal, "NUM_THREADS"))) {
        gdal <- c(gdal, paste0("NUM_THREADS=", threads))
    }
    cache <- getOption("tilework.gdal_cache_mb", 512)
    if (!is.null(cache) && route == "stream") {
        cache <- max(cache, cache_need)
    }
    list(read = rm$mode, read_reason = rm$reason, workers = workers,
        source_tile_rows = .ra_src_block_rows(layout), threads = threads,
        cache_mb = cache, gdal = gdal)
}

# Blocks as a 4-column integer matrix of halo-free core windows
# (r0, r1, c0, c1), 1-based and inclusive, with the chain's halo as
# attribute "pad". "stream" uses full-width row
# blocks sized to the memory budget, "tiles" square tiles.
.ra_blocks <- function(route, H, W, nlyr, tile_size, pad, budget,
    unit = 1L) {
    # a block and its halo: input + output + two working copies, as doubles
    bytes_per_px <- max(1, nlyr) * 8 * 4
    # whole multiples of the source's tile edge when they fit, so no tile
    # is decoded twice
    align <- function(n) if (n >= unit) (n %/% unit) * unit else n
    if (route == "tiles") {
        fit <- as.integer(floor(sqrt(budget / bytes_per_px))) - 2L * pad
        edge <- max(1L, min(tile_size, fit))
        nr <- align(edge)
        nc <- nr
        if (nr < edge) {
            # aligned down, a tile widens to use the rest of the budget
            # (fewer tiles, each still read and written once)
            wide <- as.integer(floor(budget / bytes_per_px /
                (nr + 2 * pad))) - 2L * pad
            nc <- align(max(nr, min(2L * tile_size, wide)))
        }
        nr <- min(nr, H)
        nc <- min(nc, W)
    } else {
        nc <- W
        nr <- max(1L, as.integer(budget %/% ((W + 2 * pad) * bytes_per_px)))
        nr <- align(nr)
        # a block much thinner than its halo would re-read the halo many times
        nr <- min(H, max(nr, 4L * pad))
    }
    b <- tileBounds(pixelTilePlan(pxdims = c(H, W), ncols = nc, nrows = nr))
    out <- cbind(
        r0 = as.integer(b[, "row_min"]), r1 = pmin(H, as.integer(b[, "row_max"])),
        c0 = as.integer(b[, "col_min"]), c1 = pmin(W, as.integer(b[, "col_max"]))
    )
    attr(out, "pad") <- as.integer(pad)
    out
}

# geometry of `x` that tile extents are cut from
.ra_geom <- function(x) {
    e <- as.vector(terra::ext(x))
    list(xmin = e[[1L]], ymax = e[[4L]], res = terra::res(x),
        crs = terra::crs(x))
}

# pixel indices of the halo-free core inside a padded block
.ra_core_index <- function(nrow, ncol, pad) {
    if (pad == 0L) return(NULL)
    rows <- seq.int(pad + 1L, nrow - pad)
    cols <- seq.int(pad + 1L, ncol - pad)
    rep((rows - 1L) * ncol, each = length(cols)) + rep(cols, length(rows))
}

.ra_crop <- function(v, core) {
    if (is.null(core)) v else v[core, , drop = FALSE]
}

.ra_core_ctx <- function(ctx, core) {
    if (is.null(core)) return(ctx)
    ctx$nrow <- ctx$nrow - 2L * ctx$pad
    ctx$ncol <- ctx$ncol - 2L * ctx$pad
    ctx
}

# Run a chain over one padded block. Each op sees the whole padded block; the
# halo is the SUM of every op's pad, so the core stays exact after the chain.
# Layer names travel beside the block, never as an attribute on it (setting
# one copies the block).
.ra_run_chain <- function(ops, stats, v, ctx) {
    for (k in seq_along(ops)) {
        op <- ops[[k]]
        ctx$params <- op@params
        ctx$stats <- stats[[k]]
        out <- op@kernel(v, ctx)
        if (!is.matrix(out) || nrow(out) != nrow(v)) {
            stop(sprintf(paste("[pixelOp %s] the kernel must return a matrix",
                "with one row per pixel"), op@name), call. = FALSE)
        }
        ctx$names <- colnames(out) %||% (if (ncol(out) == length(ctx$names)) {
            ctx$names
        } else {
            sprintf("%s_%d", op@name, seq_len(ncol(out)))
        })
        v <- out
    }
    list(v = v, names = ctx$names)
}

# Apply `fun(v, ctx, core)` to every block, in block order. In parallel each
# worker reopens the raster from `src`.
.ra_run_blocks <- function(x, src, blocks, parallel, parallel_params, fun) {
    H <- terra::nrow(x)
    W <- terra::ncol(x)
    pad <- attr(blocks, "pad")
    io <- attr(blocks, "io")
    by_layer <- !identical(io$read, "block")
    # rd: a reader; per layer (.px_layer_reader) when layers are stored
    # apart, so a block's read transient is one layer's, else one read
    open_reader <- function(r) {
        if (by_layer) return(.px_layer_reader(r))
        terra::readStart(r)
        list(x = r, layers = NULL)
    }
    stop_reader <- function(rd) {
        if (by_layer) return(.px_layer_reader_stop(rd))
        try(terra::readStop(rd$x), silent = TRUE)
    }
    read_window <- function(rd) {
        if (by_layer) function(x, w) .px_read_layers(rd, w) else
            .px_read_window
    }
    one <- function(rd, i) {
        b <- blocks[i, ]
        # the block with its halo, borders replicated past the image
        v <- .px_read_replicate(rd$x, c(b[["c0"]] - pad, b[["c1"]] + pad,
            b[["r0"]] - pad, b[["r1"]] + pad), read = read_window(rd))
        p <- list(v = v, nrow = b[["r1"]] - b[["r0"]] + 1L + 2L * pad,
            ncol = b[["c1"]] - b[["c0"]] + 1L + 2L * pad)
        ctx <- list(nrow = p$nrow, ncol = p$ncol, pad = pad, H = H, W = W,
            names = names(rd$x), i = i, r0 = b[["r0"]], r1 = b[["r1"]],
            c0 = b[["c0"]], c1 = b[["c1"]])
        fun(p$v, ctx, .ra_core_index(p$nrow, p$ncol, pad))
    }
    # one process (stream, or tiles on one worker): open the reader once
    if (!parallel || identical(io$workers, 1L)) {
        rd <- open_reader(x)
        on.exit(stop_reader(rd), add = TRUE)
        return(lapply(seq_len(nrow(blocks)), function(i) one(rd, i)))
    }
    main_pid <- Sys.getpid()
    worker <- function(i) {
        # a worker process gets its own bounded cache and share of threads
        if (Sys.getpid() != main_pid && !is.null(io)) {
            if (!is.null(io$cache_mb)) terra::gdalCache(io$cache_mb)
            if (!is.null(io$threads)) {
                terra::setGDALconfig("GDAL_NUM_THREADS", io$threads)
            }
        }
        rd <- open_reader(rasterFromSpec(src))
        on.exit(stop_reader(rd), add = TRUE)
        one(rd, i)
    }
    do.call(.par_lapply, c(
        list(X = seq_len(nrow(blocks)), FUN = worker),
        parallel_params
    ))
}

# integer GDAL datatypes and their ranges
.ra_int_range <- function(datatype) {
    switch(toupper(datatype),
        INT1U = c(0, 255),
        INT1S = c(-128, 127),
        INT2U = c(0, 65535),
        INT2S = c(-32768, 32767),
        INT4U = c(0, 4294967295),
        INT4S = c(-2147483648, 2147483647),
        NULL
    )
}

# Cast a block to the output datatype: integer types truncate toward zero and
# clip into range; integer input already in range passes through untouched.
.ra_cast <- function(v, datatype) {
    rng <- .ra_int_range(datatype)
    if (is.null(rng) || !length(v)) return(v)
    r <- .ra_range(v)
    if (r[[1L]] >= rng[[1L]] && r[[2L]] <= rng[[2L]]) {
        # in range: no clipping. Converting to integer truncates toward zero
        # in one copy (trunc(pmin(pmax())) would make three of the block).
        if (is.integer(v)) return(v)
        if (rng[[2L]] <= .Machine$integer.max) {
            storage.mode(v) <- "integer"
            return(v)
        }
        return(trunc(v))
    }
    d <- dim(v)
    dn <- dimnames(v)
    v <- trunc(pmin(pmax(v, rng[[1L]]), rng[[2L]]))
    if (rng[[2L]] <= .Machine$integer.max) v <- as.integer(v)
    dim(v) <- d
    dimnames(v) <- dn
    v
}

.ra_col_ranges <- function(v) {
    if (!nrow(v)) {
        return(list(min = rep(NA_real_, ncol(v)), max = rep(NA_real_, ncol(v))))
    }
    r <- vapply(seq_len(ncol(v)), function(j) .ra_range(v[, j]),
        numeric(2L))
    list(min = r[1L, ], max = r[2L, ])
}

# range(x, na.rm = TRUE) without its NA-free copy of x when there are no NAs
# (min() and max() do not copy); c(Inf, -Inf) when x has no values
.ra_range <- function(x) {
    if (!anyNA(x)) {
        if (!length(x)) return(c(Inf, -Inf))
        return(as.numeric(c(min(x), max(x))))
    }
    suppressWarnings(as.numeric(range(x, na.rm = TRUE)))
}

.ra_merge_ranges <- function(rngs) {
    list(
        min = Reduce(pmin, lapply(rngs, `[[`, "min")),
        max = Reduce(pmax, lapply(rngs, `[[`, "max"))
    )
}

# Set GDAL's block cache to `mb` (default: 5% of RAM per process, which
# decoded and written blocks fill) for the rest of the calling function,
# then restore it.
.ra_gdal_cache <- function(mb, envir = parent.frame()) {
    if (is.null(mb)) return(invisible())
    old <- terra::gdalCache()
    if (!is.finite(old) || old == mb) return(invisible())
    terra::gdalCache(mb)
    do.call(on.exit, list(substitute(terra::gdalCache(OLD), list(OLD = old)),
        add = TRUE), envir = envir)
    invisible()
}

# Multithreaded decoding (GDAL_NUM_THREADS) for the rest of the calling
# function, unless the user set it; restored (unset) after.
.ra_gdal_threads <- function(threads, envir = parent.frame()) {
    if (is.null(threads)) return(invisible())
    if (nzchar(terra::getGDALconfig("GDAL_NUM_THREADS")[[1L]])) {
        return(invisible())
    }
    terra::setGDALconfig("GDAL_NUM_THREADS", as.character(threads))
    do.call(on.exit, list(quote(terra::setGDALconfig("GDAL_NUM_THREADS", "")),
        add = TRUE), envir = envir)
    invisible()
}

# per-block work shared by both writers: run the chain, crop the halo, cast
.ra_process_block <- function(ops, stats, datatype) {
    force(ops)
    force(stats)
    force(datatype)
    function(v, ctx, core) {
        ch <- .ra_run_chain(ops, stats, v, ctx)
        out <- .ra_cast(.ra_crop(ch$v, core), datatype)
        list(out = out, names = ch$names, rng = .ra_col_ranges(out))
    }
}

.ra_nodata <- function(datatype) {
    # integer outputs keep every value (no value is reserved as nodata)
    if (is.null(.ra_int_range(datatype))) list() else list(NAflag = NA)
}

# Write rows r0..r1 (a full-width block, row-major pixels x layers) in slices
# of at most `max_mb`: terra::writeValues() converts what it is given to
# doubles in one piece, so its transient follows the slice, not the block.
.ra_write_rows <- function(template, v, r0, r1,
    max_mb = getOption("tilework.write_slice_mb", 64)) {
    n <- r1 - r0 + 1L
    W <- nrow(v) %/% n
    step <- max(1L, as.integer(floor(max_mb * 2^20 /
        (as.numeric(W) * ncol(v) * 8))))
    if (step >= n) return(terra::writeValues(template, v, r0, n))
    for (s in seq.int(0L, n - 1L, by = step)) {
        k <- min(step, n - s)
        terra::writeValues(template,
            v[seq.int(s * W + 1L, (s + k) * W), , drop = FALSE], r0 + s, k)
    }
    invisible(TRUE)
}

# "stream": row blocks written in order into one GeoTIFF; one block resident
.ra_write_stream <- function(x, blocks, proc, filename, datatype, gdal) {
    template <- NULL
    nm <- NULL
    open <- FALSE
    # a failing kernel must not leave the file open and half written
    on.exit(if (open) {
        try(terra::writeStop(template), silent = TRUE)
        unlink(filename)
    }, add = TRUE)
    rngs <- .ra_run_blocks(x, NULL, blocks, FALSE, list(),
        function(v, ctx, core) {
            b <- proc(v, ctx, core)
            if (is.null(template)) {
                template <<- terra::rast(x, nlyrs = ncol(b$out))
                names(template) <<- b$names
                nm <<- b$names
                do.call(terra::writeStart, c(list(template, filename,
                    overwrite = TRUE, datatype = datatype, gdal = gdal),
                    .ra_nodata(datatype)))
                open <<- TRUE
            }
            .ra_write_rows(template, b$out, ctx$r0, ctx$r1)
            b$rng
        })
    terra::writeStop(template)
    open <- FALSE
    out <- terra::rast(filename)
    names(out) <- nm
    rng <- .ra_merge_ranges(rngs)
    list(raster = out, min = rng$min, max = rng$max)
}

# "tiles": each worker writes its own GeoTIFF; a VRT references them
.ra_write_tiles <- function(x, src, blocks, proc, filename, datatype, gdal,
    geom, parallel_params) {
    dir_t <- paste0(tools::file_path_sans_ext(filename), "_tiles")
    unlink(dir_t, recursive = TRUE) # never mosaic a previous run's tiles
    dir.create(dir_t, recursive = TRUE, showWarnings = FALSE)
    nodata <- .ra_nodata(datatype)
    parts <- .ra_run_blocks(x, src, blocks, TRUE, parallel_params,
        function(v, ctx, core) {
            b <- proc(v, ctx, core)
            nr <- ctx$r1 - ctx$r0 + 1L
            nc <- ctx$c1 - ctx$c0 + 1L
            e <- c(
                geom$xmin + (ctx$c0 - 1L) * geom$res[[1L]],
                geom$xmin + ctx$c1 * geom$res[[1L]],
                geom$ymax - ctx$r1 * geom$res[[2L]],
                geom$ymax - (ctx$r0 - 1L) * geom$res[[2L]]
            )
            tile <- terra::rast(nrows = nr, ncols = nc, nlyrs = ncol(b$out),
                extent = terra::ext(e), crs = geom$crs)
            names(tile) <- b$names
            terra::values(tile) <- b$out
            f <- file.path(dir_t, sprintf("t_%05d.tif", ctx$i))
            do.call(terra::writeRaster, c(list(tile, f, overwrite = TRUE,
                datatype = datatype, gdal = gdal), nodata))
            list(file = f, names = b$names, rng = b$rng)
        })
    files <- vapply(parts, `[[`, character(1L), "file")
    terra::vrt(files, filename = filename, overwrite = TRUE,
        set_names = TRUE)
    out <- terra::rast(filename)
    names(out) <- parts[[1L]]$names
    rng <- .ra_merge_ranges(lapply(parts, `[[`, "rng"))
    list(raster = out, min = rng$min, max = rng$max)
}


# The number of workers the parallel settings would give: 1 for sequential,
# the future plan's workers, or the BiocParallel param's.
.ra_workers <- function(parallel_params = list()) {
    method <- tolower(parallel_params$method %||% getTileworkParMethod())
    switch(method,
        sequential = 1L,
        future = as.integer(future::nbrOfWorkers()),
        biocparallel = {
            .check_package("BiocParallel")
            as.integer(BiocParallel::bpnworkers(
                .bpparam(parallel_params$BPPARAM)))
        },
        1L
    )
}

# route = "auto": the filename's extension when given; else tiles only when
# they can run in parallel on an image large enough to amortise them (mifr's
# measured crossover is ~15 Mpx). Memory does not decide it: both routes are
# bounded by memory_gb.
.ra_auto_route <- function(filename, workers, pixels, row_fits = TRUE) {
    if (!is.null(filename)) {
        vrt <- grepl("\\.vrt$", filename, ignore.case = TRUE)
        return(list(route = if (vrt) "tiles" else "stream",
            reason = "filename extension"))
    }
    if (!isTRUE(row_fits)) {
        return(list(route = "tiles", reason = paste(
            "a stream run would need a GDAL cache larger than memory_gb",
            "(rows of source and output tiles); tiles decode and write each",
            "tile once")))
    }
    min_px <- getOption("tilework.tiles_min_px", 15e6)
    if (workers > 1L && pixels >= min_px) {
        return(list(route = "tiles", reason = sprintf(
            "%d workers and %.3g Mpx >= %.3g Mpx", workers, pixels / 1e6,
            min_px / 1e6)))
    }
    list(route = "stream", reason = if (workers <= 1L) {
        "one worker: tiles would only add overhead"
    } else {
        sprintf("%.3g Mpx < %.3g Mpx: too small to amortise tiles",
            pixels / 1e6, min_px / 1e6)
    })
}
