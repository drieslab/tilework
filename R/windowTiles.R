#' @include generics.R
#' @include tileBounds.R
#' @include tileGroup.R
NULL

# cutTiles ####

#' @name cutTiles
#' @title Cut Equal-Sized Tiles from a Window
#' @family tile processing
#' @description
#' Cut many equal-sized tiles out of one in-memory window: one native array
#' slice per tile (no per-pixel R loops), bound into the output with a single
#' transpose. Together with [blockGroup()] and
#' `getBoundedData(as = "array")` this reads one window per block of tiles
#' instead of one read per tile.
#'
#' Bounds are pixel bounds `c(col_min, col_max, row_min, row_max)`, 1-based,
#' rows counted from the top, in the same pixel grid as `window_bound`.
#' @param window array `rows x cols x layers`, or a matrix (one layer), whose
#'   `[1, 1]` element is pixel (`window_bound[3]`, `window_bound[1]`), such as
#'   the result of `getBoundedData(<SpatRaster>, window_bound, as = "array")`
#'   or `getBoundedData(<SpatVector>, window_bound, template = )`.
#' @param window_bound numeric of length 4. Pixel bounds of `window`.
#' @param bounds numeric matrix `n x 4` (or a length 4 vector for one tile) of
#'   tile pixel bounds, such as the result of [tileBounds()]. All tiles must
#'   have the same width and height.
#' @param fill value for tile pixels outside `window`. Coerced to the type of
#'   `window`.
#' @returns For an array window, an array `n x height x width x layers`; for
#'   a matrix window, an array `n x height x width`. Tile `k` is
#'   `out[k, , , ]`, with row 1 at its top. The storage mode of `window` is
#'   kept.
#' @seealso [blockGroup()], [tileBounds()], [getBoundedData()]
#' @examples
#' m <- matrix(1:100, nrow = 10, ncol = 10, byrow = TRUE)
#' b <- rbind(c(1, 3, 1, 3), c(5, 7, 2, 4), c(9, 11, 9, 11))
#' tiles <- cutTiles(m, c(1, 10, 1, 10), b, fill = 0L)
#' dim(tiles)
#' tiles[1, , ]
#' tiles[3, , ] # reaches past the window: filled
#' @export
cutTiles <- function(window, window_bound, bounds, fill = NA) {
    is_mat <- is.matrix(window)
    if (is_mat) {
        dw <- c(dim(window), 1L)
    } else {
        if (!is.array(window) || length(dim(window)) != 3L) {
            stop("[cutTiles] `window` must be a matrix or a 3D array ",
                "(rows x cols x layers)", call. = FALSE)
        }
        dw <- dim(window)
    }
    checkmate::assert_integerish(window_bound, len = 4L, any.missing = FALSE)
    if (is.null(dim(bounds))) bounds <- matrix(bounds, nrow = 1L)
    checkmate::assert_matrix(bounds, ncols = 4L, min.rows = 1L)
    checkmate::assert_integerish(bounds, any.missing = FALSE)
    if (window_bound[[4L]] - window_bound[[3L]] + 1 != dw[[1L]] ||
            window_bound[[2L]] - window_bound[[1L]] + 1 != dw[[2L]]) {
        stop("[cutTiles] `window_bound` does not match the window dims ",
            dw[[1L]], " x ", dw[[2L]], call. = FALSE)
    }
    w <- bounds[, 2L] - bounds[, 1L] + 1
    h <- bounds[, 4L] - bounds[, 3L] + 1
    if (any(w != w[[1L]]) || any(h != h[[1L]])) {
        stop("[cutTiles] all tiles must have the same width and height",
            call. = FALSE)
    }
    n <- nrow(bounds)
    w <- as.integer(w[[1L]])
    h <- as.integer(h[[1L]])
    R <- dw[[1L]]
    C <- dw[[2L]]
    L <- dw[[3L]]
    checkmate::assert_scalar(fill, na.ok = TRUE)
    storage.mode(fill) <- typeof(window)

    # window row / col offsets of each tile (tile row a is window row r0 + a)
    r0 <- as.integer(bounds[, 3L] - window_bound[[3L]])
    c0 <- as.integer(bounds[, 1L] - window_bound[[1L]])
    inside <- r0 >= 0L & r0 + h <= R & c0 >= 0L & c0 + w <= C
    hs <- seq_len(h)
    ws <- seq_len(w)

    # Slice each tile (all layers) into one column of a tile-major
    # (h * w * L) x n matrix, then transpose: t() gives n x (h * w * L), which
    # is the memory layout of an n x h x w x L array (k varies fastest).
    tmpl <- array(fill, if (is_mat) c(h, w) else c(h, w, L)) # vapply() template
    slice <- if (is_mat) {
        function(rr, cc) window[rr, cc, drop = FALSE]
    } else {
        function(rr, cc) window[rr, cc, , drop = FALSE]
    }
    M <- vapply(seq_len(n), function(k) {
        rr <- r0[[k]] + hs
        cc <- c0[[k]] + ws
        if (inside[[k]]) return(slice(rr, cc))
        # tile reaching outside the window: fill, then copy the overlap
        okr <- rr >= 1L & rr <= R
        okc <- cc >= 1L & cc <= C
        tl <- tmpl
        if (any(okr) && any(okc)) {
            if (is_mat) {
                tl[okr, okc] <- slice(rr[okr], cc[okc])
            } else {
                tl[okr, okc, ] <- slice(rr[okr], cc[okc])
            }
        }
        tl
    }, tmpl, USE.NAMES = FALSE)
    dim(M) <- c(h * w * L, n)
    out <- t(M)
    dim(out) <- if (is_mat) c(n, h, w) else c(n, h, w, L)
    out
}

# blockGroup ####

#' @name blockGroup
#' @title Group Tiles by Block
#' @family tile processing
#' @description
#' Group the tiles of a plan by the square block their centre falls in, so a
#' caller can read one window per group (the union of its tiles' bounds, see
#' `groupBounds()`) and cut all of its tiles from it with [cutTiles()].
#'
#' Tile bounds come from [tileBounds()] (padding included). The centre of a
#' tile is the middle of its bounds. For pixel bounds, blocks are `block`
#' pixels wide, counted from pixel 1 at the top left: a centre in column
#' `col` and row `row` is in block `(floor((row - 1) / block),
#' floor((col - 1) / block))`. For spatial bounds, blocks are `block` CRS
#' units wide on a grid with origin `(0, 0)`.
#'
#' `groupBounds()` returns the union bounds of every group of a `tileGroup`:
#' the range of its tiles' columns and rows (or x and y).
#' @param tiles `tilePlan` (for `blockGroup()`), usually a `pointTilePlan`
#'   with `output = "pixel"` or a `pixelTilePlan`.
#' @param block numeric. Block size in the units of the bounds (pixels for
#'   pixel bounds).
#' @param raster `SpatRaster` (optional). Passed to [tileBounds()] for a
#'   `pointTilePlan` whose `input` and `output` differ.
#' @param x `tileGroup`.
#' @returns `blockGroup()`: a [tileGroup()] over `tiles`. Each group is an
#'   integer vector of tile indices (`x@groups[[g]]`, in plan order), named
#'   `"r<block row>_c<block col>"`, and the groups are ordered by block row
#'   (top first), then block column. Its metadata (`x$group`, `x$n_tiles` and
#'   the 4 bound columns) holds each group's union bounds, as
#'   `groupBounds()` returns them.
#'
#'   `groupBounds()`: numeric matrix with one row per group (rownames are the
#'   group names) and the 4 bound columns of [tileBounds()].
#' @seealso [tileBounds()], [cutTiles()], [getBoundedData()], [tileGroup()]
#' @examples
#' f <- system.file("ex/elev.tif", package = "terra")
#' r <- terra::rast(f)
#' tp <- pointTilePlan(input = "spatial", output = "pixel")
#' set.seed(1)
#' tp$coords <- terra::spatSample(r, 20, xy = TRUE, values = FALSE,
#'     na.rm = TRUE)
#' tp$width <- 9
#' tp$height <- 9
#'
#' tg <- blockGroup(tp, block = 40, raster = r)
#' tg
#' wb <- groupBounds(tg, raster = r)
#' wb
#'
#' # one window read per group, then all of its tiles
#' b <- tileBounds(tp, raster = r)
#' g <- 1
#' win <- getBoundedData(r, wb[g, ], extend = TRUE, as = "array")
#' tiles <- cutTiles(win, wb[g, ], b[tg@groups[[g]], , drop = FALSE])
#' dim(tiles)
#' @export
blockGroup <- function(tiles, block = 2048L, raster = NULL) {
    checkmate::assert_class(tiles, "tilePlan")
    checkmate::assert_number(block, lower = 0, finite = TRUE)
    if (block <= 0) stop("[blockGroup] `block` must be positive", call. = FALSE)
    b <- tileBounds(tiles, raster = raster)
    if (nrow(b) == 0L) {
        return(tileGroup(tiles, groups = list()))
    }
    pixel <- colnames(b)[[1L]] == "col_min"
    cx <- (b[, 1L] + b[, 2L]) / 2
    cy <- (b[, 3L] + b[, 4L]) / 2
    if (pixel) {
        bc <- floor((cx - 1) / block)
        br <- floor((cy - 1) / block) # rows count down from the top
    } else {
        bc <- floor(cx / block)
        br <- -floor(cy / block) # top (largest y) first
    }
    key <- paste0("r", br, "_c", bc)
    first <- !duplicated(key)
    ord <- order(br[first], bc[first])
    lev <- key[first][ord]
    groups <- split(seq_len(nrow(b)), factor(key, levels = lev))
    groups <- lapply(groups, as.integer)

    ub <- .union_bounds(b, groups)
    meta <- data.frame(group = names(groups), n_tiles = lengths(groups),
        ub, row.names = NULL, check.names = FALSE)
    tileGroup(tiles, groups = groups, metadata = meta)
}

#' @rdname blockGroup
#' @export
groupBounds <- function(x, raster = NULL) {
    checkmate::assert_class(x, "tileGroup")
    b <- tileBounds(x@tp, raster = raster)
    groups <- lapply(seq_along(x@groups), function(g) .group_tile_idx(x, g))
    names(groups) <- names(x@groups) %||% paste0("group_", seq_along(groups))
    .union_bounds(b, groups)
}

# helpers ####

# union bounds (range of each bound column) of tile bounds `b` per group
.union_bounds <- function(b, groups) {
    ub <- vapply(groups, function(g) {
        bg <- b[g, , drop = FALSE]
        c(min(bg[, 1L]), max(bg[, 2L]), min(bg[, 3L]), max(bg[, 4L]))
    }, numeric(4L))
    ub <- matrix(ub, ncol = 4L, byrow = TRUE,
        dimnames = list(names(groups), colnames(b)))
    ub
}


# pointTileApply ####

#' @name pointTileApply
#' @title Apply a function over tiles centred on points, with masks
#' @family tile processing
#' @description
#' Cut a fixed-size tile around each point of a pixel-output
#' [pointTilePlan()] from a raster and call `FUN` on batches of them, reading
#' one window per block of nearby tiles ([blockGroup()],
#' `tileApply(merge_read = TRUE)`). With polygons `y`, each tile also gets the
#' mask of its own polygon: the pixels of the polygon whose `field` value is
#' the tile's index.
#'
#' This is the composition image models need (a cell-centred tile and its
#' segmentation mask per cell); it is shared by callers that cannot load more
#' than \pkg{tilework} and \pkg{terra}, such as a model worker process.
#' @param x a `SpatRaster`. In-memory rasters are packed for workers.
#' @param plan a [pointTilePlan()] with pixel output, one tile per point, in
#'   the raster's coordinates.
#' @param FUN `function(tiles, masks, i)`: `tiles` an array
#'   `tiles x height x width x layers` (row 1 = top), `masks` a logical array
#'   `tiles x height x width` (`NULL` without `y`), `i` the tile indices into
#'   `plan`.
#' @param y optional polygons (`SpatVector`) in the raster's coordinates.
#' @param field name of the integer field of `y` holding the index of the
#'   tile each polygon belongs to.
#' @param lyr layers of `x` to read (default all)
#' @param fill value of tile pixels outside the raster
#' @param batch_size integer. tiles per call of `FUN`
#' @param block integer. tiles whose centres fall in the same `block` x
#'   `block` pixel square are cut from one window
#' @param parallel_params list. See [parallel_params]. Default sequential,
#'   which suits a `FUN` holding a model.
#' @param ... passed to [tileApply()]. `simplify = TRUE` (default here)
#'   returns one result per batch.
#' @returns list of `FUN`'s results, one per batch, in block order
#' @examples
#' r <- terra::rast(nrows = 50, ncols = 50, vals = 1:2500,
#'     ext = c(0, 50, 0, 50))
#' p <- pointTilePlan(input = "spatial", output = "pixel",
#'     coords = cbind(c(10, 40), c(20, 30)), width = 5, height = 5)
#' res <- pointTileApply(r, p, function(tiles, masks, i) dim(tiles))
#' @export
pointTileApply <- function(x, plan, FUN, y = NULL, field = NULL, lyr = NULL,
        fill = NA, batch_size = 64L, block = 2048L,
        parallel_params = list(method = "sequential"), ...) {
    checkmate::assert_class(x, "SpatRaster")
    checkmate::assert_class(plan, "pointTilePlan")
    checkmate::assert_function(FUN)
    checkmate::assert_int(batch_size, lower = 1L)
    if (!is.null(y)) {
        checkmate::assert_class(y, "SpatVector")
        checkmate::assert_string(field)
    }
    plan$rast_dims <- dim(x)[1:2]
    plan$extent <- terra::ext(x)
    tg <- blockGroup(plan, block = block, raster = x)
    if (length(tg@groups) == 0L) return(list())
    # disk-backed rasters are reopened by workers from their files; other
    # data travels packed
    rx <- if (!any(terra::inMemory(x)) && all(nzchar(terra::sources(x)))) {
        x
    } else {
        token(terra::wrap(x))
    }
    dots <- list(...)
    if (is.null(dots$simplify)) dots$simplify <- TRUE
    a <- c(list(rx, tiles = tg, merge_read = TRUE, batch_size = batch_size,
        get_params_x = list(lyr = lyr, fill = fill),
        parallel_params = parallel_params), dots)
    if (is.null(y)) {
        a$FUN <- function(tiles, .I) FUN(tiles, NULL, .I)
    } else {
        a$y <- token(terra::wrap(y))
        a$get_params_y <- list(field = field, background = 0L)
        # labels hold tile indices; the first dimension is the tile, so `.I`
        # recycles per tile
        a$FUN <- function(tiles, labels, .I) FUN(tiles, labels == .I, .I)
    }
    do.call(tileApply, a)
}
