#' @include generics.R

# docs ####

#' @name getBoundedData
#' @title Get Data Within Bounds
#' @family tile processing
#' @description
#' Subset or otherwise make available only the data that is within the provided
#' bounds. Accepted bounds types depends on the data.
#'
#' A related lower-level function is [getTile()] which handles data/`tile*`
#' interactions and bound info collection. `getTile()` calls this generic
#' for its data selection capabilities.
#'
#' @section Bounds types:
#'
#' Depending on the method, different bound types are used. Current expected
#' patterns are:
#' - `numeric` of length 4: pixel bounds
#'   `c(col_min, col_max, row_min, row_max)`, 1-based, rows from the top
#'   (`SpatRaster` and `SpatVector` with a `template`)
#' - `SpatExtent`
#'
#' @section `SpatRaster` snapping:
#'
#' `getBoundedData()` is implemented for `SpatRaster`, `SpatExtent` using
#' [terra::window()]. This uses terra's default snapping behavior (equivalent to
#' `snap = "near"` in [terra::crop()]), with no way to set another strategy.
#'
#' **For more precise boundary control:**
#' - Use pixel-based indexing via the `SpatRaster`, `numeric` method
#' - Use `pixelTilePlan()` for exact pixel-level tiling
#' - Add padding with `tiles + pad_value` to ensure spatial context
#' - Use [terra::crop()] directly if you need `snap = "out"` or `snap = "in"`
#'
#' @section Boundary Inclusivity:
#'
#' Adjacent tiles share exact boundaries. Since \{tilework\} does not know the
#' format or representation of the underlying data, it does not enforce whether
#' those boundaries are inclusive or exclusive. It is up to the
#' `getBoundedData()` implementation to decide how features on shared edges are
#' handled.
#'
#' The existing \{terra\} methods do not implement inclusive/exclusive boundary
#' control because raster pixel snapping and padding make exact boundary
#' behavior largely irrelevant for that format. For point or tabular data,
#' features on a shared boundary may appear in multiple tiles unless the
#' implementation applies its own filtering (e.g. `>=` vs `>` comparisons).
#' The tile's grid position can be passed via `get_params` from [getTile()] to
#' inform which edges are interior.
#'
#' @param x data
#' @param bound bounds to filter with
#' @param extend logical (default = `FALSE`) whether to extend tile data to reach
#' expected tile dimensions
#' @param fill numeric. if `extend = TRUE`, what value to fill with
#' @param as **`SpatRaster`, `numeric` only** character. `"SpatRaster"`
#'   (default) returns a `SpatRaster`; `"array"` reads the window with
#'   [terra::readValues()] (no crop) and returns a numeric array
#'   `rows x cols x layers` (row 1 = top of the window), with values identical
#'   to `terra::as.array(terra::crop(...))`. Storage is integer when terra reads
#'   integers (integer file datatypes) and `fill` is `NA` or a whole number.
#'   Bounds partly outside the raster give the in-image part, or with
#'   `extend = TRUE` the full window filled with `fill` outside the image.
#'   Bounds entirely outside give `NULL`, or with `extend = TRUE` an all-`fill`
#'   array. Works with in-memory rasters.
#' @param template **`SpatVector`/`SpatVectorProxy`, `numeric` only**
#'   `SpatRaster` whose grid the pixel bounds refer to. Only its extent,
#'   resolution and CRS are used; it need not hold values.
#' @param field **`SpatVector`/`SpatVectorProxy`, `numeric` only** character
#'   (optional). Name of a numeric attribute of `x` to burn in. `NULL`
#'   (default) burns the index of each geometry in `x` (its row number).
#'   Required for a `SpatVectorProxy`.
#' @param background **`SpatVector`/`SpatVectorProxy`, `numeric` only** value
#'   for pixels not covered by a geometry. Default `0L`.
#' @section `SpatVector` pixel windows (label masks):
#'
#' `getBoundedData(<SpatVector>, <numeric>, template = r)` takes pixel bounds
#' `c(col_min, col_max, row_min, row_max)` on the grid of `r` and rasterises
#' the geometries of `x` that intersect that window onto exactly that window
#' ([terra::rasterize()], a pixel is covered when its centre is inside a
#' polygon). The result is a matrix `rows x cols` (row 1 = top) covering the
#' full bounds, also where they reach past `r`: integer when the burned values
#' are whole numbers (always so with `field = NULL`), double otherwise. Where
#' geometries overlap, the one later in `x` wins. In-memory `SpatVector`s
#' work; a `SpatVectorProxy` is queried for the window's extent first.
#' @section Pixel bounds outside the raster:
#'
#' The `SpatRaster`, `numeric` method takes pixel bounds
#' `c(col_min, col_max, row_min, row_max)` (1-based, rows counted from the top).
#' Bounds may reach past the raster. With `extend = TRUE` the result always has
#' the requested size, `fill` is used where the bounds leave the raster (on the
#' side where they leave it), and bounds entirely outside the raster return an
#' all-`fill` raster on the same grid. With `extend = FALSE` only the part
#' inside the raster is returned, and bounds entirely outside it return `NULL`.
#' @examples
#' f <- system.file("ex/elev.tif", package = "terra")
#' r <- terra::rast(f)
#'
#' pixel_selection <- getBoundedData(r, c(10, 50, 30, 40))
#' plot(pixel_selection)
#'
#' extent_selection <- getBoundedData(r, ext(6, 6.5, 49.7, 50))
#' plot(extent_selection)
#'
#' # pixel window as an array, filled past the image edge
#' a <- getBoundedData(r, c(-4, 5, 1, 10), extend = TRUE, as = "array")
#' dim(a)
#'
#' # label mask of polygons on the same window
#' v <- terra::vect(system.file("ex/lux.shp", package = "terra"))
#' m <- getBoundedData(v, c(-4, 5, 1, 10), template = r)
#' dim(m)
#'
#' @seealso [getTile()]
NULL

#' @rdname getBoundedData
#' @export
setMethod(
    "getBoundedData", signature("SpatRaster", "numeric"),
    function(x, bound, extend = FALSE, fill = NA,
        as = c("SpatRaster", "array")) {
        checkmate::assert_numeric(bound, len = 4L, any.missing = FALSE)
        checkmate::assert_flag(extend)
        as <- match.arg(as, c("SpatRaster", "array"))
        if (as == "array") {
            return(.px_read_array(x, bound, extend = extend, fill = fill))
        }
        b <- .px_clamp(bound, dim(x))

        # bounds entirely outside the raster: nothing to read
        if (is.null(b)) {
            if (!extend) return(NULL)
            return(.px_fill_rast(x, bound, fill = fill))
        }

        # get px tile from x as r
        r <- x[b[[3L]]:b[[4L]], b[[1L]]:b[[2L]], drop = FALSE]

        if (!extend) {
            return(r)
        }

        # missing pixels per side: left, right, top (rows above row 1),
        # bottom (rows below the last row)
        bdiff <- c(
            b[[1L]] - bound[[1L]],
            bound[[2L]] - b[[2L]],
            b[[3L]] - bound[[3L]],
            bound[[4L]] - b[[4L]]
        )

        if (all(bdiff == 0)) return(r)

        # terra::extend() takes a numeric of (left, right, bottom, top)
        r <- terra::extend(r, bdiff[c(1L, 2L, 4L, 3L)], fill = fill)
        r
    }
)

#' @rdname getBoundedData
#' @export
setMethod(
    "getBoundedData", signature("SpatRaster", "SpatExtent"),
    function(x, bound, extend = FALSE, fill = NA) {
        terra::window(x) <- bound
        if (!extend) {
           return(x)
        }
      
        x <- terra::extend(x, bound, fill = fill)
        x
    }
)

#' @rdname getBoundedData
#' @export
setMethod(
    "getBoundedData", signature("SpatVectorProxy", "SpatExtent"),
    function(x, bound) {
        terra::query(x, extent = bound)
    }
)

#' @rdname getBoundedData
#' @export
setMethod(
    "getBoundedData", signature("SpatVector", "numeric"),
    function(x, bound, template, field = NULL, background = 0L) {
        .vect_label_window(x, bound, template = template, field = field,
            background = background)
    }
)

#' @rdname getBoundedData
#' @export
setMethod(
    "getBoundedData", signature("SpatVectorProxy", "numeric"),
    function(x, bound, template, field = NULL, background = 0L) {
        checkmate::assert_class(template, "SpatRaster")
        if (is.null(field)) {
            stop("[getBoundedData] a SpatVectorProxy needs `field`: ",
                "geometry indices are not known before the query",
                call. = FALSE)
        }
        e <- .px_bounds_to_ext(template, bound)
        sv <- terra::query(x, extent = terra::ext(e))
        .vect_label_window(sv, bound, template = template, field = field,
            background = background)
    }
)

# helpers ####

# Clamp pixel bounds (col_min, col_max, row_min, row_max) to a raster of
# dims `d` = c(nrow, ncol, ...). NULL when the bounds miss the raster.
.px_clamp <- function(bound, d) {
    b <- c(
        max(bound[[1L]], 1L),
        min(bound[[2L]], d[[2L]]),
        max(bound[[3L]], 1L),
        min(bound[[4L]], d[[1L]])
    )
    if (b[[1L]] > b[[2L]] || b[[3L]] > b[[4L]]) return(NULL)
    b
}

# Read pixel bounds of `x` as an array rows x cols x layers (row 1 = top)
# with terra::readValues() (no crop). Integer storage is kept when terra
# reads integers (integer file datatypes) and `fill` is NA or whole.
.px_read_array <- function(x, bound, extend = FALSE, fill = NA) {
    checkmate::assert_integerish(bound, len = 4L, any.missing = FALSE)
    checkmate::assert_number(fill, na.ok = TRUE)
    bound <- as.integer(bound)
    nl <- terra::nlyr(x)
    b <- .px_clamp(bound, dim(x))

    v <- NULL
    if (!is.null(b)) {
        nr <- b[[4L]] - b[[3L]] + 1L
        nc <- b[[2L]] - b[[1L]] + 1L
        terra::readStart(x)
        on.exit(terra::readStop(x), add = TRUE)
        v <- .px_read_window(x, b)
        # cells are row-major within the window: cols vary fastest
        v <- aperm(array(v, c(nc, nr, nl)), c(2L, 1L, 3L))
    }

    if (!extend) {
        return(v) # NULL when the bounds miss the raster
    }

    keep_int <- (is.null(v) || is.integer(v)) &&
        (is.na(fill) || fill == round(fill))
    fill <- if (keep_int) as.integer(fill) else as.numeric(fill)
    if (!is.null(v) && !keep_int) storage.mode(v) <- "double"

    NR <- bound[[4L]] - bound[[3L]] + 1L
    NC <- bound[[2L]] - bound[[1L]] + 1L
    if (!is.null(v) && nr == NR && nc == NC) return(v)

    out <- array(fill, c(NR, NC, nl))
    if (!is.null(v)) {
        out[b[[3L]] - bound[[3L]] + seq_len(nr),
            b[[1L]] - bound[[1L]] + seq_len(nc), ] <- v
    }
    out
}

# Pixels of in-image pixel bounds `b` (col_min, col_max, row_min, row_max)
# as a row-major cells x layers matrix (cols vary fastest). The caller opens
# reading (terra::readStart) once for many windows.
.px_read_window <- function(x, b) {
    terra::readValues(x, row = b[[3L]], nrows = b[[4L]] - b[[3L]] + 1L,
        col = b[[1L]], ncols = b[[2L]] - b[[1L]] + 1L, mat = TRUE)
}

# A raster opened for window reads one layer at a time. terra's
# readValues() on many layers holds a double copy of all of them on top of
# the result (measured ~13x an integer block); layer by layer that transient
# is one layer's, and the block is filled in place. Stop with
# .px_layer_reader_stop().
.px_layer_reader <- function(x) {
    layers <- lapply(seq_len(terra::nlyr(x)), function(k) {
        l <- x[[k]]
        terra::readStart(l)
        l
    })
    list(x = x, layers = layers)
}

.px_layer_reader_stop <- function(rd) {
    for (l in rd$layers) try(terra::readStop(l), silent = TRUE)
    invisible()
}

# .px_read_window() through a layer reader: same matrix (integer when every
# layer reads as integer), one layer read at a time
.px_read_layers <- function(rd, b) {
    nr <- b[[4L]] - b[[3L]] + 1L
    nc <- b[[2L]] - b[[1L]] + 1L
    v <- NULL
    for (k in seq_along(rd$layers)) {
        vk <- terra::readValues(rd$layers[[k]], row = b[[3L]], nrows = nr,
            col = b[[1L]], ncols = nc)
        if (is.null(v)) {
            v <- matrix(vector(typeof(vk), length(vk)), length(vk),
                length(rd$layers), dimnames = list(NULL, names(rd$x)))
        } else if (!is.integer(vk) && is.integer(v)) {
            storage.mode(v) <- "double"
        }
        v[, k] <- vk
    }
    v
}

# Pixels of pixel bounds `bound`, which may reach past the image, as a
# row-major cells x layers matrix; outside pixels repeat the nearest edge
# pixel (replicated borders, as image filters expect). `read(x, b)` reads an
# in-image window (default: all layers in one terra call).
.px_read_replicate <- function(x, bound, read = .px_read_window) {
    bound <- as.integer(bound)
    b <- .px_clamp(bound, dim(x))
    v <- read(x, b)
    if (identical(b, bound)) return(v)
    rr <- seq.int(bound[[3L]], bound[[4L]])
    cc <- seq.int(bound[[1L]], bound[[2L]])
    ri <- pmin(pmax(rr, b[[3L]]), b[[4L]]) - b[[3L]]
    ci <- pmin(pmax(cc, b[[1L]]), b[[2L]]) - b[[1L]] + 1L
    idx <- rep(ri * (b[[2L]] - b[[1L]] + 1L), each = length(cc)) +
        rep(ci, length(rr))
    v[idx, , drop = FALSE]
}

# Spatial extent c(xmin, xmax, ymin, ymax) of pixel bounds `bound`
# (col_min, col_max, row_min, row_max) on the grid of SpatRaster `x`,
# including bounds partly or wholly outside `x`.
.px_bounds_to_ext <- function(x, bound) {
    e <- .ext_to_num_vec(ext(x))
    rs <- terra::res(x)
    c(
        e[[1L]] + (bound[[1L]] - 1) * rs[[1L]],
        e[[1L]] + bound[[2L]] * rs[[1L]],
        e[[4L]] - bound[[4L]] * rs[[2L]],
        e[[4L]] - (bound[[3L]] - 1) * rs[[2L]]
    )
}

# All-`fill` SpatRaster covering pixel bounds `bound`
# (col_min, col_max, row_min, row_max) on the grid of `x`, including bounds
# that lie partly or wholly outside `x`.
.px_fill_rast <- function(x, bound, fill = NA) {
    e <- .px_bounds_to_ext(x, bound)
    out <- terra::rast(
        nrows = bound[[4L]] - bound[[3L]] + 1L,
        ncols = bound[[2L]] - bound[[1L]] + 1L,
        nlyrs = terra::nlyr(x),
        xmin = e[[1L]], xmax = e[[2L]], ymin = e[[3L]], ymax = e[[4L]],
        crs = terra::crs(x),
        names = names(x)
    )
    terra::values(out) <- fill
    out
}

# Rasterise the geometries of `x` that intersect pixel bounds `bound` onto
# exactly that window of the grid of `template` (terra's cell-centre rule).
# Returns a matrix rows x cols (row 1 = top) covering the full bounds, also
# where they reach past `template`: `field` values (or the index of the
# geometry in `x`), `background` elsewhere.
.vect_label_window <- function(x, bound, template, field = NULL,
        background = 0L) {
    checkmate::assert_class(template, "SpatRaster")
    checkmate::assert_integerish(bound, len = 4L, any.missing = FALSE)
    checkmate::assert_number(background, na.ok = TRUE)
    nr <- as.integer(bound[[4L]] - bound[[3L]] + 1L)
    nc <- as.integer(bound[[2L]] - bound[[1L]] + 1L)

    if (is.null(field)) {
        vals <- seq_len(nrow(x))
    } else {
        checkmate::assert_string(field)
        if (!field %in% names(x)) {
            stop("[getBoundedData] field '", field, "' not found in x",
                call. = FALSE)
        }
        vals <- x[[field, drop = TRUE]]
        if (!is.numeric(vals)) {
            stop("[getBoundedData] field '", field, "' must be numeric",
                call. = FALSE)
        }
    }
    as_int <- is.integer(vals) || checkmate::test_integerish(vals)
    out <- matrix(if (as_int) as.integer(background) else background, nr, nc)
    if (nrow(x) == 0L) return(out)

    e <- terra::ext(.px_bounds_to_ext(template, bound))
    # cheap bounding-box prefilter, then the exact intersect test
    hit <- which(terra::relate(x, e, "intersects")[, 1L])
    if (length(hit) == 0L) return(out)

    win <- terra::rast(e, nrows = nr, ncols = nc, crs = terra::crs(template))
    lr <- terra::rasterize(x[hit], win, field = vals[hit],
        background = background)
    m <- terra::as.matrix(lr, wide = TRUE)
    dimnames(m) <- NULL
    storage.mode(m) <- if (as_int) "integer" else "double"
    m
}
