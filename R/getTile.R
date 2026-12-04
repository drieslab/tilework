#' @include generics.R
#' @include pointTilePlan.R

# docs ####

#' @name getTile
#' @title Get Tile
#' @family tile processing
#' @description
#' Get specific tile(s) from the data based on a `tile*` object. Indexing via
#' `i` and `j` params is used to select the tile(s) to get, in a manner similar
#' to `[` extraction of bounds from `tile*` objects.
#'
#' **All params are usable with any method except when otherwise stated.**
#'
#' This generic handles data/`tile*` object interactions. For simple selection
#' of data based on a set of bounds, see the low-level generic [getBoundedData()].
#'
#' The `character` method only works for filetypes readable by \{terra\}.
#'
#' New `x` data types should automatically work with this generic as long as a
#' `getBoundedData()` method is created for it. A specific `getTile()` method
#' is only needed if additional params/operations should be performed before
#' the tile selection, (for example layer selection with raster data).
#'
#' @param x data
#' @param tiles `tile*` object
#' @param i **ANY except tileIterator** tile vector index or row index if `j` is
#'   also provided. For a `tilePlan`, `NULL` (default) selects all tiles (all
#'   rows when `j` is given).
#' @param j **ANY except tileIterator** tile col index
#' @param pad (optional) additional padding to apply before tile retrieval.
#'   Useful for temporarily increasing padding without affecting `tile*` object.
#' @param sel_params list of named params to pass to the tile `[` selection call.
#'   Rarely needed; covers internal `[` options such as `expand_grid`.
#' @param advance **`tileIterator` only** logical (default = TRUE). Whether to
#'   advance the iterator.
#' @param lyr **`SpatRaster` only** if provided, which layers/channels to include
#' @param extend **`pixelTilePlan` only** logical (default = FALSE). Whether to
#'   extend tile data to reach expected tile dimensions
#' @param fill **`pixelTilePlan` only** numeric. if `extend = TRUE`, what value to
#'   fill with
#' @param \dots additional params to pass to [`[`][bracket] `tilePlan` indexing
#' @returns `list` of tile data
#' @seealso [getBoundedData()]
#' @examples
#' f <- system.file("ex/elev.tif", package = "terra")
#' r <- terra::rast(f)
#' tp <- tilePlan("pixel")
#' tp$pxdims <- dim(r)[1:2]
#' tp$nrows <- 10
#' tp$ncols <- 10
#'
#' # get tiles from specific array grid indices.
#' tile_list <- getTile(f, tp, i = 3, j = 5)
#' force(tile_list)
#' plot(tile_list[[1]])
#'
#' # get tiles via iteration
#' iter <- tileIterator(tp, batch_size = 3)
#' b1 <- getTile(r, iter) # get first batch of 3...
#' b2 <- getTile(r, iter) # get second batch of 3...
NULL


# methods ####

## tilePlan ####

#' @rdname getTile
#' @export
setMethod(
    "getTile", signature("token", "tilePlan"),
    function(x, tiles, ...) {
        getTile(x[], tiles, ...) # unwrap and re-call.
    }
)

#' @rdname getTile
#' @export
setMethod(
    "getTile", signature("ANY", "tilePlan"),
    function(x, tiles, i = NULL, j, pad = NULL, sel_params = list(), ...) {
        checkmate::assert_integerish(i, null.ok = TRUE)
        checkmate::assert_list(sel_params)
        if (!is.null(pad)) {
            checkmate::assert_numeric(pad)
            tiles <- tiles + pad
        }
        if (is.null(i)) {
            # default: all tiles, or all rows when `j` is given
            i <- if (missing(j)) seq_len(length(tiles)) else seq_len(nrow(tiles))
        }
        if (missing(j)) {
            bounds_list <- do.call("[", c(list(tiles, i), sel_params))
        } else {
            bounds_list <- do.call("[", c(list(tiles, i, j), sel_params))
        }
        lapply(bounds_list, function(b) {
            do.call(getBoundedData, c(list(x, b), list(...)))
        })
    }
)

#' @rdname getTile
#' @param ext **`SpatRaster` or raster filepath (`character`) only** `numeric`
#'   or `SpatExtent` (optional) Set an extent before extracting tiles from raster.
#' @param prefer **`character` filepath only** character. Hint for file reading
#' (`"raster"` or `"vector"`). If provided, skips automatic type detection.
#' @param noflip **`character` filepath only** logical, one per file. Passed to
#'   [terra::rast()]; `FALSE` reads an image without georeferencing upside
#'   down, as terra does by default. `tileApply()` sets it to match the
#'   `SpatRaster` it reopens.
#' @param src_lyr **`character` filepath only** integer (optional). Layers of
#'   the opened file(s) to keep before `lyr` is applied. `tileApply()` sets it
#'   when the `SpatRaster` it reopens is a subset or reordering of the layers
#'   of its file(s); `lyr` then indexes the layers of that `SpatRaster`.
#' @export
setMethod(
    "getTile", signature("character", "tilePlan"),
    function(x, tiles, prefer = NULL, ext = NULL, noflip = TRUE,
        src_lyr = NULL, ...) {
        .assert_terra_source(x)
        if (!is.null(src_lyr) || !all(noflip)) {
            x <- rasterFromSpec(list(f = x, noflip = noflip,
                src_lyr = src_lyr))
        } else {
            x <- .terra_read(x, prefer = prefer)
        }
        if (!is.null(ext)) ext(x) <- ext
        getTile(x, tiles, ...)
    }
)

#' @rdname getTile
#' @export
setMethod(
    "getTile", signature("SpatRaster", "tilePlan"),
    function(x, tiles, lyr = NULL, extend = FALSE, fill = NA, ...) {
        checkmate::assert_integerish(lyr, null.ok = TRUE)
        checkmate::assert_flag(extend)
        if (!is.null(lyr)) x <- x[[lyr]]
        callNextMethod(x, tiles, extend = extend, fill = fill, ...)
    }
)

#' @rdname getTile
#' @export
setMethod(
    "getTile", signature("SpatRaster", "pointTilePlan"),
    function(x, tiles, lyr = NULL, extend = FALSE, fill = NA, ...) {
        checkmate::assert_integerish(lyr, null.ok = TRUE)
        checkmate::assert_flag(extend)
        if (!is.null(lyr)) x <- x[[lyr]]
        # for cross-mode conversion, populate rast metadata from raster
        if (tiles@input != tiles@output) {
            tiles@rast_dims <- dim(x)[1:2]
            tiles@extent <- .ext_to_num_vec(ext(x))
        }
        callNextMethod(x, tiles, extend = extend, fill = fill, ...)
    }
)

## tileGroup ####

#' @rdname getTile
#' @export
setMethod(
    "getTile", signature("SpatRaster", "tileGroup"),
    function(x, tiles, i, j, lyr = NULL, ...) {
        checkmate::assert_integerish(lyr, null.ok = TRUE)
        if (!is.null(lyr)) x <- x[[lyr]]
        if (missing(j)) {
            callNextMethod(x, tiles, i = i, ...)
        } else {
            callNextMethod(x, tiles, i = i, j = j, ...)
        }
    }
)

#' @rdname getTile
#' @export
setMethod(
    "getTile", signature("ANY", "tileGroup"),
    function(x, tiles, i, j, ...) {
        checkmate::assert_integerish(i)
        if (missing(j)) {
            if (!.has_active(tiles)) {
                stop("getTile: tileGroup `j` may only be omitted when an active group is set.\n", call. = FALSE)
            }
            j <- tiles@active
        }
        g <- tiles@groups[[j]]

        # dispatch to getTile() tilePlan methods
        if (!.is_ij_group(g)) {
            # g is vector index
            getTile(x, tiles[], i = g[i], ...)
        } else {
            # expand to ij pairlist then get indices of interest
            ij <- .g_index(g, i)
            getTile(x, tiles[], i = ij[[1L]], j = ij[[2L]], sel_params = list(expand_grid = FALSE), ...)
        }
    }
)

## tileIterator ####

#' @rdname getTile
#' @export
setMethod(
    "getTile", signature("ANY", "tileIterator"),
    function(x, tiles, advance = TRUE, ...) {
        dots <- list(...)
        if (any(names(dots) %in% c("i", "j"))) {
            stop("i and j indexing are not used with `tileIterator`\n", call. = FALSE)
        }
        getTile(x, tiles[], i = tiles$next_indices(advance = advance), ...)
    }
)
