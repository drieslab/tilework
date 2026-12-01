#' @include generics.R
#' @include pointTilePlan.R
#' @include pixelTilePlan.R
NULL

# docs ####

#' @name tileBounds
#' @title Tile Bounds as a Matrix
#' @family tile processing
#' @description
#' Get the bounds of many tiles at once as one numeric matrix, with padding
#' applied. The values are those of `tiles[i]`, but computed in one vectorised
#' step for `pointTilePlan` (all four `input`/`output` modes) and
#' `pixelTilePlan`, so bounds for 100,000 tiles take milliseconds. Other plans
#' fall back to binding `tiles[i]`.
#'
#' Pixel bounds use the convention of `pixelTilePlan` and pixel-output
#' `pointTilePlan`: `c(col_min, col_max, row_min, row_max)`, 1-based, rows
#' counted from the top of the image. They may lie below 1 or past the image
#' for tiles at or beyond its edge.
#'
#' For a `pointTilePlan` with `input = "spatial"` and `output = "pixel"`, a
#' spatial centre `(x, y)` is in pixel
#' `col = floor((x - xmin) / xres) + 1`, `row = floor((ymax - y) / yres) + 1`,
#' and the tile is centred on that pixel as for `input = "pixel"`: an odd
#' `width` gives `col - (width - 1) / 2` to `col + (width - 1) / 2`, an even
#' one is one pixel longer to the right (and bottom).
#' @param tiles `tilePlan`
#' @param i integer (optional). Tile indices; `NULL` (default) for all tiles.
#' @param raster `SpatRaster` (optional). **`pointTilePlan` only**. For a plan
#'   whose `input` and `output` differ, the raster whose dims and extent are
#'   used for the conversion (as [getTile()] does with a `SpatRaster`).
#'   Without it, the plan's `$rast_dims` and `$extent` must be set.
#' @param ... not used.
#' @returns numeric matrix with one row per tile in `i` and 4 columns:
#'   `xmin, xmax, ymin, ymax` for spatial bounds, or
#'   `col_min, col_max, row_min, row_max` for pixel bounds.
#' @seealso [blockGroup()], [cutTiles()], [getBoundedData()]
#' @examples
#' tp <- pointTilePlan(input = "spatial", output = "pixel")
#' tp$coords <- cbind(x = c(10.2, 50.7, 99.9), y = c(5.5, 60.1, 99.9))
#' tp$width <- 9
#' tp$height <- 9
#' tp$rast_dims <- c(100, 100)
#' tp$extent <- c(0, 100, 0, 100)
#' tileBounds(tp)
#' tileBounds(tp + 2, i = 2)
#'
#' px <- pixelTilePlan(pxdims = c(100, 100), ncols = 25)
#' tileBounds(px)
#'
#' sp <- spatialTilePlan(ext = c(0, 10, 0, 10), n = 4)
#' tileBounds(sp)
NULL

.bounds_cols_spatial <- c("xmin", "xmax", "ymin", "ymax")
.bounds_cols_pixel <- c("col_min", "col_max", "row_min", "row_max")

# methods ####

#' @rdname tileBounds
#' @export
setMethod("tileBounds", signature("pointTilePlan"),
    function(tiles, i = NULL, raster = NULL, ...) {
        .guard_tile_dims(tiles)
        i <- .tile_bounds_index(tiles, i)
        x <- tiles
        if (!is.null(raster) && x@input != x@output) {
            checkmate::assert_class(raster, "SpatRaster")
            x@rast_dims <- dim(raster)[1:2]
            x@extent <- .ext_to_num_vec(ext(raster))
        }
        p <- x@pad
        xy <- x@coords[i, , drop = FALSE]

        if (x@input == "spatial" && x@output == "spatial") {
            hw <- x@tile_dims[[2L]] / 2
            hh <- x@tile_dims[[1L]] / 2
            b <- cbind(xy[, 1L] - hw, xy[, 1L] + hw,
                xy[, 2L] - hh, xy[, 2L] + hh)
            b <- .do_tile_pad_mat(b, p)
            cols <- .bounds_cols_spatial
        } else if (x@output == "pixel") {
            if (x@input == "spatial") {
                .guard_rast_dims(x)
                .guard_ext(x)
                xy <- .point_s2p_centres(xy, x@extent, x@rast_dims)
            }
            b <- .point_px_bounds_mat(xy, x@tile_dims)
            b <- trunc(.do_tile_pad_mat(b, p)) # as.integer() in `[`
            cols <- .bounds_cols_pixel
        } else { # pixel -> spatial
            .guard_rast_dims(x)
            .guard_ext(x)
            e <- x@extent
            d <- x@rast_dims
            xres <- (e[[2L]] - e[[1L]]) / d[[2L]]
            yres <- (e[[4L]] - e[[3L]]) / d[[1L]]
            px <- .point_px_bounds_mat(xy, x@tile_dims)
            b <- cbind(
                e[[1L]] + (px[, 1L] - 1) * xres,
                e[[1L]] + px[, 2L] * xres,
                e[[4L]] - px[, 4L] * yres,
                e[[4L]] - (px[, 3L] - 1) * yres
            )
            # as in `[`, the pad is added to the spatial bounds
            b <- .do_tile_pad_mat(b, p)
            cols <- .bounds_cols_spatial
        }
        storage.mode(b) <- "double"
        dimnames(b) <- list(NULL, cols)
        b
    }
)

#' @rdname tileBounds
#' @export
setMethod("tileBounds", signature("pixelTilePlan"),
    function(tiles, i = NULL, ...) {
        i <- .tile_bounds_index(tiles, i)
        td <- tiles@tile_dims
        ij <- .tile_idx_to_ij(tiles, i)
        r <- ij[[1L]]
        cc <- ij[[2L]]
        b <- cbind(
            td[[2L]] * (cc - 1) + 1,
            td[[2L]] * cc,
            td[[1L]] * (r - 1) + 1,
            td[[1L]] * r
        )
        b <- trunc(.do_tile_pad_mat(b, tiles@pad))
        storage.mode(b) <- "double"
        dimnames(b) <- list(NULL, .bounds_cols_pixel)
        b
    }
)

#' @rdname tileBounds
#' @export
setMethod("tileBounds", signature("tilePlan"),
    function(tiles, i = NULL, ...) {
        i <- .tile_bounds_index(tiles, i)
        bl <- tiles[i]
        spatial <- length(bl) > 0L && inherits(bl[[1L]], "SpatExtent")
        b <- vapply(bl, function(e) {
            if (inherits(e, "SpatExtent")) e <- .ext_to_num_vec(e)
            as.numeric(e[1:4])
        }, numeric(4L))
        b <- matrix(b, ncol = 4L, byrow = TRUE)
        dimnames(b) <- list(NULL,
            if (spatial) .bounds_cols_spatial else .bounds_cols_pixel)
        b
    }
)

# helpers ####

.tile_bounds_index <- function(tiles, i) {
    n <- length(tiles)
    if (is.null(i)) return(seq_len(n))
    checkmate::assert_integerish(i, lower = 1, upper = n, any.missing = FALSE)
    as.integer(i)
}

# matrix version of .do_tile_pad()
.do_tile_pad_mat <- function(b, pad = 0) {
    if (pad == 0) return(b)
    b[, c(1L, 3L)] <- b[, c(1L, 3L)] - pad
    b[, c(2L, 4L)] <- b[, c(2L, 4L)] + pad
    b
}

# matrix version of .point_tile_bounds_px(): pixel centres (n x 2: col, row)
# to c(col_min, col_max, row_min, row_max). Centres are truncated to integer.
.point_px_bounds_mat <- function(xymat, tile_dims) {
    cx <- trunc(xymat[, 1L])
    cy <- trunc(xymat[, 2L])
    w <- as.integer(tile_dims[[2L]])
    h <- as.integer(tile_dims[[1L]])
    col_min <- cx - (w - 1L) %/% 2L
    row_min <- cy - (h - 1L) %/% 2L
    cbind(col_min, col_min + w - 1, row_min, row_min + h - 1)
}
