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
#' - `numeric` of length 4 (xmin, xmax, ymin, ymax)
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
#' @seealso [getTile()]
NULL

#' @rdname getBoundedData
#' @export
setMethod(
    "getBoundedData", signature("SpatRaster", "numeric"),
    function(x, bound, extend = FALSE, fill = NA) {
        checkmate::assert_numeric(bound, len = 4L, any.missing = FALSE)
        checkmate::assert_flag(extend)
        b <- c(
            max(bound[[1L]], 1L),
            min(bound[[2L]], ncol(x)),
            max(bound[[3L]], 1L),
            min(bound[[4L]], nrow(x))
        )

        # bounds entirely outside the raster: nothing to read
        if (b[[1L]] > b[[2L]] || b[[3L]] > b[[4L]]) {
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

# helpers ####

# All-`fill` SpatRaster covering pixel bounds `bound`
# (col_min, col_max, row_min, row_max) on the grid of `x`, including bounds
# that lie partly or wholly outside `x`.
.px_fill_rast <- function(x, bound, fill = NA) {
    e <- .ext_to_num_vec(ext(x))
    rs <- terra::res(x)
    nc <- bound[[2L]] - bound[[1L]] + 1L
    nr <- bound[[4L]] - bound[[3L]] + 1L
    out <- terra::rast(
        nrows = nr, ncols = nc, nlyrs = terra::nlyr(x),
        xmin = e[[1L]] + (bound[[1L]] - 1) * rs[[1L]],
        xmax = e[[1L]] + bound[[2L]] * rs[[1L]],
        ymin = e[[4L]] - bound[[4L]] * rs[[2L]],
        ymax = e[[4L]] - (bound[[3L]] - 1) * rs[[2L]],
        crs = terra::crs(x),
        names = names(x)
    )
    terra::values(out) <- fill
    out
}
