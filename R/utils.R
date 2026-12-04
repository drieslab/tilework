# GDAL accepts connection strings that are not filesystem paths: subdataset
# selectors such as "GTIFF_DIR:2:/path.tif" (how terra::sources() reports a
# multi-page TIFF) or 'NETCDF:"f.nc":var', and virtual filesystems such as
# /vsicurl/, /vsizip/, /vsis3/. checkmate::assert_file_exists() rejects all of
# them, which made multi-page rasters unusable even though terra reads them
# happily. Accept anything that is either a real file or looks like a GDAL
# connection string, and let .terra_read() be the real arbiter -- it already
# errors clearly when terra cannot open the source.
.is_gdal_connection <- function(x) {
    grepl("^/vsi[a-z0-9_]+/", x) | grepl("^[A-Za-z0-9_]+:.+:", x)
}

.assert_terra_source <- function(x) {
    checkmate::assert_character(x, min.len = 1L, any.missing = FALSE)
    ok <- file.exists(x) | .is_gdal_connection(x)
    if (!all(ok)) {
        stop(call. = FALSE,
            "[getTile] not a readable file or GDAL connection string:\n  ",
            paste(x[!ok], collapse = "\n  "))
    }
    invisible(TRUE)
}

.terra_read <- function(x, prefer = NULL, vect_params = list(), rast_params = list()) {
    rast_params$noflip <- rast_params$noflip %||% TRUE # expect no CRS
    vect_params$proxy <- vect_params$proxy %||% TRUE # read as SpatVectorProxy

    # if expected type
    if (!is.null(prefer)) {
        prefer <- match.arg(prefer, c("vector", "raster"))
        return(switch(prefer,
            "raster" = .terra_read_raster(x, rast_params),
            "vector" = .terra_read_vector(x, vect_params)
        ))
    }

    # fallback: try with handling
    try_rast <- try(.terra_read_raster(x, rast_params), silent = TRUE)
    if (!inherits(try_rast, "try-error")) {
        return(try_rast)
    }
    try_vect <- try(.terra_read_vector(x, vect_params), silent = TRUE)
    if (!inherits(try_vect, "try-error")) {
        return(try_vect)
    }
    stop("[fileConnect] File not readable by {terra}\n", call. = FALSE)
}

.terra_read_raster <- function(x, rast_params = list()) {
    do.call(terra::rast, c(list(x), rast_params))
}

.terra_read_vector <- function(x, vect_params = list()) {
    do.call(terra::vect, c(list(x), vect_params))
}

# Describe how a worker can reopen the disk-backed SpatRaster `x` so that it
# matches `x`:
#   f       unique source files (passed to workers as the data)
#   noflip  per file; FALSE where `x` was opened flipped (terra's
#           `noflip = FALSE` on an image without georeferencing), so the
#           reopened rows come out in the same order as in `x`
#   src_lyr layers of the stack read from `f` that make up `x`, in order, or
#           NULL when `x` is all layers of `f` (a layer subset such as
#           `r[[c(1, 3)]]` or a reordered stack would otherwise come back as
#           every layer of the file)
#   ext     extent of `x` (it may have been overridden)
.raster_reopen_spec <- function(x) {
    f <- unique(terra::sources(x))
    .guard_disk_terra_raster(f)

    src <- terra::sources(x, bands = TRUE) # one row per layer
    flip_sid <- terra::is.flipped(x) # one per data source (sid)
    flip_lyr <- if (length(flip_sid) == max(src$sid)) {
        flip_sid[src$sid]
    } else {
        rep(any(flip_sid), nrow(src))
    }
    noflip <- !vapply(f, function(u) any(flip_lyr[src$source == u]),
        logical(1L), USE.NAMES = FALSE)

    nl_file <- vapply(seq_along(f), function(k) {
        terra::nlyr(.terra_read_raster(f[[k]], list(noflip = noflip[[k]])))
    }, numeric(1L))
    offset <- cumsum(c(0, utils::head(nl_file, -1L)))
    src_lyr <- as.integer(offset[match(src$source, f)] + src$bands)
    if (identical(src_lyr, seq_len(sum(nl_file)))) src_lyr <- NULL

    list(
        f = f,
        noflip = noflip,
        src_lyr = src_lyr,
        ext = .ext_to_num_vec(ext(x))
    )
}

#' @title Reopen a raster elsewhere
#' @name rasterSpec
#' @description
#' `rasterSpec()` describes how another R session (a parallel worker, a
#' subprocess) can reopen a `SpatRaster` exactly as it is here: its source
#' files with the orientation they were opened with (terra flips an image
#' without georeferencing unless `noflip = TRUE`), the layers in use, the
#' extent and the layer names. An in-memory raster travels packed
#' ([terra::wrap()]). `rasterFromSpec()` reopens it.
#'
#' `rasterFromSpec()` calls only \pkg{terra} and base R, and its environment
#' is the base environment, so it can be shipped to a session that does not
#' load \pkg{tilework}.
#' @param x a `SpatRaster`
#' @param spec a list from `rasterSpec()`
#' @returns `rasterSpec()`: a list with `f` (files), `noflip` (one per file),
#'   `src_lyr` (layers of the files that make up `x`, or `NULL` for all),
#'   `ext` and `names`; or `packed` for an in-memory raster.
#'   `rasterFromSpec()`: the `SpatRaster`.
#' @examples
#' r <- terra::rast(nrows = 5, ncols = 5, nlyrs = 2, vals = 1:50)
#' f <- tempfile(fileext = ".tif")
#' terra::writeRaster(r, f)
#' s <- rasterSpec(terra::rast(f)[[2]])
#' rasterFromSpec(s)
#' @export
rasterSpec <- function(x) {
    checkmate::assert_class(x, "SpatRaster")
    if (any(terra::inMemory(x)) || !all(nzchar(terra::sources(x)))) {
        return(list(packed = terra::wrap(x)))
    }
    s <- .raster_reopen_spec(x)
    s$names <- names(x)
    s
}

#' @rdname rasterSpec
#' @export
rasterFromSpec <- function(spec) {
    if (!is.null(spec$packed)) return(terra::unwrap(spec$packed))
    f <- spec$f
    noflip <- spec$noflip
    if (is.null(noflip)) noflip <- TRUE
    noflip <- rep_len(noflip, length(f))
    r <- if (length(unique(noflip)) == 1L) {
        terra::rast(f, noflip = noflip[[1L]])
    } else {
        terra::rast(lapply(seq_along(f), function(k) {
            terra::rast(f[[k]], noflip = noflip[[k]])
        }))
    }
    if (!is.null(spec$src_lyr)) r <- r[[spec$src_lyr]]
    if (!is.null(spec$ext)) terra::ext(r) <- spec$ext
    if (!is.null(spec$names)) names(r) <- spec$names
    r
}
environment(rasterFromSpec) <- baseenv()

# getTile() params that make getTile(<character>) reopen `spec` faithfully.
# noflip / src_lyr are only included when they differ from the defaults.
.raster_reopen_get_params <- function(spec) {
    p <- list(
        prefer = "raster", # to getTile,character
        ext = spec$ext # to getTile,character
    )
    if (!all(spec$noflip)) p$noflip <- spec$noflip
    if (!is.null(spec$src_lyr)) p$src_lyr <- spec$src_lyr
    p
}

# callback that reopens `spec` in a worker. `lyr` is not applied here: it is
# a getTile() param and getTile(<SpatRaster>) applies it.
# The callback only calls {terra} (through rasterFromSpec(), whose
# environment is base), and its environment holds only `spec` and that
# function, so it runs on workers whatever {tilework} version they load.
.raster_reopen_callback <- function(spec) {
    env <- new.env(parent = baseenv())
    env$spec <- spec
    env$reopen <- rasterFromSpec
    fn <- function(x) {
        s <- spec
        s$f <- if (isS4(x)) x@data else x # unwrap token
        s$names <- NULL
        reopen(s)
    }
    environment(fn) <- env
    fn
}

# Build a SpatVector of rectangle polygons from an n x 4 bounds matrix
# (xmin, xmax, ymin, ymax). Each rectangle is a closed 5-point ring.
# Constructs the 5-column geom matrix (geom, part, x, y, hole) required
# by terra::vect() for polygon input.
.tile_bounds_to_sv <- function(bounds, ids = seq_len(nrow(bounds))) {
    xmin <- bounds[, 1L]; xmax <- bounds[, 2L]
    ymin <- bounds[, 3L]; ymax <- bounds[, 4L]
    xs <- c(rbind(xmin, xmax, xmax, xmin, xmin))
    ys <- c(rbind(ymin, ymin, ymax, ymax, ymin))
    g <- cbind(rep(ids, each = 5L), 1L, xs, ys, 0L)
    terra::vect(g, type = "polygons", atts = data.frame(tile = ids))
}

# convert SpatExtent to unnamed numeric vector
.ext_to_num_vec <- function(x) {
    out <- x[]
    names(out) <- NULL
    out
}

# x: tilePlan or matrix-like
# i: index
# returns: i and j as a list of row then col indices.
.tile_idx_to_ij <- function(x, i) {
    i_idx <- floor(i / ncol(x)) + 1L
    no_resid <- i %% ncol(x) == 0L
    i_idx[no_resid] <- i_idx[no_resid] - 1L
    j_idx <- i %% ncol(x)
    j_idx[j_idx == 0L] <- ncol(x)
    list(i_idx, j_idx)
}

# x: tilePlan or matrix-like
# i: row index
# j: col index
# returns: tile index as a numeric
.ij_to_tile_idx <- function(x, i, j) {
    if (any(i > nrow(x))) {
        stop("[.ij_to_tile_idx] not that many rows", call. = FALSE)
    }
    if (any(j > ncol(x))) {
        stop("[.ij_to_tile_idx] not that many cols", call. = FALSE)
    }
    ((i - 1) * ncol(x)) + j
}

# convenience for getting all the args supplied to the function as a list
# `keep` - character, names of input args to keep
# `toplevel` - numeric number of levels to go up the callstack
#  ... additional params to capture
.get_args_list <- function (toplevel = 1L, keep = NULL, ...) {
    a <- as.list(as.environment(parent.frame(toplevel)))
    if (!is.null(keep)) {
        a <- a[names(a) %in% keep]
    }
    c(a, list(...))
}

# ID random across nodes and workers
.random_id <- function(len = 12L) {
    sampleset <- c(LETTERS, letters, seq(from = 0, to = 9))
    paste0(sample(sampleset, size = len, replace = TRUE), collapse = "")
}

# consistent timestamping
.timestamp <- function () {
    format(Sys.time(), "%Y-%m-%d %H:%M:%S")
}

.check_package <- function(x) {
    if (length(x) > 1L) {
        lapply(x, function(x_i) .check_package(x_i))
        return(invisible())
    }

    if (requireNamespace(x, quietly = TRUE)) return(invisible())
    stop(sprintf("{%s} is not installed yet.", x), call. = FALSE)
    invisible()
}

.color_yellow <- function(x) {
    if (isatty(stdout())) paste0("\033[33m", x, "\033[0m") else x
}

.print_list <- function(x, pre = "") {
    if (length(x) == 0) {
        cat("<empty>\n")
    }
    ns <- names(x)
    if (length(ns) != length(x)) {
        stop("all elements must be named")
    }
    x <- lapply(x, function(i) {
        if (is.character(i) || is.logical(i) || is.factor(i) ||
            is.numeric(i)) {
            return(as.character(i))
        }
        .print_fallback(i)
    })
    cat(sprintf("%s%s : %s", pre, format(ns), x), sep = "\n")
    invisible(x)
}

.print_fallback <- function(x) {
    sprintf("<%s> length %d", class(x), length(x))
}

.handle_warnings <- function(expr) {
    warnings <- character(0)
    result <- withCallingHandlers(expr, warning = function(w) {
        warnings <<- c(warnings, conditionMessage(w))
        invokeRestart("muffleWarning")
    })
    list(result = result, warnings = warnings)
}

# backwards compat
if (getRversion() < "4.4.0") {
    `%||%` <- function(x, y) {
        if (is.null(x)) y else x
    }
}

