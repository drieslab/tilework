#' @include tileApply.R

#' @name tileApply-group
#' @title Hierarchical Tile Group Processing
#' @family tile processing
#' @description
#' Apply functions across tileGroup objects with control over parallelization
#' strategy. Useful when tiles are organized into logical groups that need
#' different processing or aggregation.
#'
#' **`token`** is a stand-in for any input data class (e.g. `SpatRaster`,
#' `SpatExtent`, filepath, etc). See [redispatch_tileapply]
#' and [extending_tilework] for further information.
#'
#' @section Parallelization Strategies:
#' - `"groups"` - Process groups in parallel, tiles within groups sequentially
#' - `"tiles"` - Process groups sequentially, tiles within groups in parallel
#'
#' @section Special Function Parameters:
#' Your `FUN` can optionally include these special parameters:
#' - `.I` - tile number (integer)
#' - `.TILE` - tile bounds/metadata
#' - `.R` - tile row number
#' - `.C` - tile column number
#' - `.GROUP` - current group name (character)
#' - `.SETUP_OUT` - the output of `setup_FUN`
#'
#' @section Window reads (`merge_read = TRUE`):
#' Tiles that lie close together (such as those of a [blockGroup()]) can be
#' read together: per group, `x` is read once over the union of the group's
#' tile bounds (`getBoundedData(as = "array")`) and its tiles are cut from that
#' window in memory with [cutTiles()]. `FUN` is then called once per batch of
#' up to `batch_size` tiles instead of once per tile:
#'
#' - `FUN(tiles_x, ...)`: `tiles_x` an array `n x height x width x layers`
#'   (tile `k` is `tiles_x[k, , , ]`, row 1 at its top).
#' - `FUN(tiles_x, tiles_y, ...)` when `y` is given: for a `SpatVector`,
#'   `tiles_y` is an integer label array `n x height x width` rasterised on
#'   the grid of `x` (`get_params_y` takes `field` and `background`, see
#'   [getBoundedData()]); for a `SpatRaster` on the same grid as `x`, an array
#'   like `tiles_x`.
#' - `.I` is the vector of the batch's tile numbers and `.TILE` its matrix of
#'   pixel bounds ([tileBounds()]); `.GROUP` and `.SETUP_OUT` are as above.
#'
#' Requires `parallel_strategy = "groups"`, a `SpatRaster` `x` and pixel tile
#' bounds (a `pixelTilePlan`, or a `pointTilePlan` with `output = "pixel"`).
#' `get_params_x` takes `lyr` (layers, repeats allowed) and `fill` (value past
#' the raster's edge). As in the per-tile path, `SpatRaster`/`SpatVector`
#' inputs are reopened from file in each worker. A [token][token-class] is
#' passed as is (wrapped `terra` objects are unwrapped in the worker), so
#' in-memory data can be used with a sequential plan.
#'
#' Your `setup_FUN` can optionally include these special parameters:
#' - `.GROUP` - current group name (character)
#' - `.X` - the input `x` object
#' - `.Y` - the input `y` object (when provided)
#'
#' @param x input data 1
#' @param y input data 2 (optional)
#' @param tiles `tileGroup` object
#' @param FUN function to apply to each tile
#' @param get_params_x named list. Additional params to pass to [getTile()] for
#'   `x`
#' @param get_params_y named list. Additional params to pass to [getTile()] for
#'   `y`
#' @param pad_y numeric. Additional padding applied to `y` tiling so `x` has
#'   full spatial context of `y`
#' @param parallel_strategy character. `"groups"` to parallelize across groups,
#'   or `"tiles"` to parallelize within groups
#' @param setup_FUN function. Optional per-group initialization function when
#'   `parallel_strategy = "groups"`. Output is accessible within `FUN` as
#'   `.SETUP_OUT`
#' @param callback_x function. Optional preprocessing function for `x` per
#'   worker when `parallel_strategy = "groups"`
#' @param callback_y function. Optional preprocessing function for `y` per
#'   worker when `parallel_strategy = "groups"`
#' @param group_FUN function. Optional function to apply to each group's results
#' @param log logical. Whether to log processing steps
#' @param logpath character. Log file path (if log = `TRUE`)
#' @param simplify logical. Whether to flatten group results into single list.
#'   Group names will not be retained.
#' @param parallel_params named param list. See [parallel_params]
#' @param verbose verbosity. `TRUE`, `FALSE` or `"debug"` for more info on
#'   stack tracing.
#' @param merge_read logical (default `FALSE`). Read each group in one window
#'   and call `FUN` on batches of tiles. See the Window reads section.
#' @param batch_size integer (optional). With `merge_read = TRUE`, the maximum
#'   number of tiles per call of `FUN`. `NULL` (default): one call per group.
#' @param \dots additional params to pass to [`[`][bracket]
#'
#' @seealso [tileApply], [tileGroup()], [tileGroup-class], [blockGroup()]
#'
#' @examples
#' f <- system.file("ex/elev.tif", package = "terra")
#' r <- terra::rast(f)
#'
#' # Create tile plan
#' tp <- tilePlan("spatial")
#' ext(tp) <- ext(r)
#' length(tp) <- 16
#'
#' # Organize into groups (e.g., by geographic region)
#' tg <- tileGroup(tp, groups = list(
#'     "north" = 1:8, # northern tiles
#'     "south" = 9:16, # southern tiles
#'     "corners" = c(1, 4, 13, 16) # corner tiles
#' ))
#'
#' # Process groups in parallel, with group-level aggregation
#' results <- tileApply(r,
#'     tiles = tg,
#'     parallel_strategy = "groups",
#'     FUN = function(tile, .I, .GROUP) {
#'         # Process individual tile
#'         list(
#'             tile_id = .I,
#'             group = .GROUP,
#'             stats = terra::global(tile, c("mean", "sd"), na.rm = TRUE)
#'         )
#'     },
#'     group_FUN = function(group_results, .GROUP) {
#'         # Aggregate results within each group
#'         means <- sapply(group_results, function(x) x$stats$mean)
#'         list(
#'             group = .GROUP,
#'             n_tiles = length(group_results),
#'             group_mean = mean(means),
#'             group_range = range(means)
#'         )
#'     }
#' )
#'
#' # Results organized by group
#' str(results)
NULL

# methods ####

#* token x ####

#' @rdname tileApply-group
#' @export
setMethod(
    "tileApply", signature("token", "missing", "tileGroup"),
    function(
        x, tiles, FUN,
        get_params_x = list(),
        parallel_strategy = c("groups", "tiles"),
        setup_FUN = NULL,
        group_FUN = NULL,
        callback_x = NULL,
        log = FALSE,
        logpath = getTileworkLogDir(),
        simplify = FALSE,
        parallel_params = list(),
        verbose = NULL,
        merge_read = FALSE,
        batch_size = NULL,
        ...) {
        parallel_strategy <- match.arg(parallel_strategy, choices = c("groups", "tiles"))
        .check_merge_read(merge_read, batch_size, parallel_strategy)
        checkmate::assert_list(get_params_x)
        checkmate::assert_list(parallel_params)
        checkmate::assert_function(FUN)
        checkmate::assert_function(group_FUN, null.ok = TRUE)

        .dmsg(.v = verbose, "[tileApply] running...", plist = list(...))

        a <- .get_args_list(...) # get all args
        # remove args not used downstream
        a$parallel_strategy <- NULL
        if (parallel_strategy == "tiles") {
            a$merge_read <- NULL
            a$batch_size <- NULL
            a$setup_FUN <- NULL
            a$callback_x <- NULL
        }

        switch(parallel_strategy,
            "groups" = do.call(.tapp_par_groups, a),
            "tiles" = do.call(.tapp_seq_groups, a)
        )
    }
)

#* token,token xy ####

#' @rdname tileApply-group
#' @export
setMethod(
    "tileApply", signature("token", "token", "tileGroup"),
    function(
        x, y, tiles, FUN,
        get_params_x = list(),
        get_params_y = list(),
        pad_y = NULL,
        parallel_strategy = c("groups", "tiles"),
        setup_FUN = NULL,
        group_FUN = NULL,
        callback_x = NULL,
        callback_y = NULL,
        log = FALSE,
        logpath = getTileworkLogDir(),
        simplify = FALSE,
        parallel_params = list(),
        verbose = NULL,
        merge_read = FALSE,
        batch_size = NULL,
        ...) {
        parallel_strategy <- match.arg(parallel_strategy, choices = c("groups", "tiles"))
        .check_merge_read(merge_read, batch_size, parallel_strategy)
        checkmate::assert_list(get_params_x)
        checkmate::assert_list(get_params_y)
        checkmate::assert_list(parallel_params)
        checkmate::assert_function(FUN)
        checkmate::assert_function(group_FUN, null.ok = TRUE)

        .dmsg(.v = verbose, "[tileApply] running...", plist = list(...))

        a <- .get_args_list(...) # get all args
        # remove args not used downstream
        a$parallel_strategy <- NULL
        if (parallel_strategy == "tiles") {
            a$merge_read <- NULL
            a$batch_size <- NULL
            a$setup_FUN <- NULL
            a$callback_x <- NULL
        }

        switch(parallel_strategy,
            "groups" = do.call(.tapp_par_groups, a),
            "tiles" = do.call(.tapp_seq_groups, a)
        )
    }
)

# specific methods ####

#' @rdname redispatch_tileapply
#' @export
setMethod(
    "redispatch_tileapply", signature("character", "tileGroup"),
    function(sig, tiles, ...) {
        sig <- .handle_warnings(.terra_read(sig))$result
        redispatch_tileapply(sig, tiles, ...)
    }
)

#' @rdname redispatch_tileapply
#' @export
setMethod(
    "redispatch_tileapply", signature("SpatVector", "tileGroup"),
    function(sig, tiles, parallel_strategy = c("groups", "tiles"), ...) {
        parallel_strategy <- match.arg(parallel_strategy, c("groups", "tiles"))
        f <- terra::sources(sig)
        f <- unique(f)
        .guard_disk_terra_vector(f)

        a <- list(f, tiles, parallel_strategy = parallel_strategy, ...)
        if (parallel_strategy == "tiles") { # tiles par only
            a$default_get_params <- list(
                prefer = "vector" # to getTile,character
            )
        } else { # groups par only
            a$default_callback <- function(x) {
                .terra_read(x[], prefer = "vector") # unwrap and read svp
            }
        }

        do.call(callNextMethod, a)
    }
)

#' @rdname redispatch_tileapply
#' @export
setMethod(
    "redispatch_tileapply", signature("SpatRaster", "tileGroup"),
    function(
        sig, tiles, param_xy,
        parallel_strategy = c("groups", "tiles"),
        ...) {
        param_xy <- match.arg(param_xy, c("x", "y"))
        parallel_strategy <- match.arg(parallel_strategy, c("groups", "tiles"))
        spec <- .raster_reopen_spec(sig)

        # `lyr` (in get_params_*) is applied by getTile(<SpatRaster>), not here
        a <- list(spec$f, tiles, param_xy = param_xy,
            parallel_strategy = parallel_strategy, ...)
        if (parallel_strategy == "tiles") { # tiles par only
            a$default_get_params <- .raster_reopen_get_params(spec)
        } else { # groups par only
            a$default_callback <- .raster_reopen_callback(spec)
        }

        do.call(callNextMethod, a)
    }
)

#' @rdname redispatch_tileapply
#' @export
setMethod("redispatch_tileapply", signature("ANY", "tileGroup"), function(
        sig, tiles,
        default_get_params = list(),
        default_callback = NULL,
        param_xy,
        parallel_strategy = c("groups", "tiles"),
        verbose = NULL,
        ...) {
    dots <- list(...)
    # to redispatch_tileapply (ANY,ANY) method when callback_* handling is not needed
    parallel_strategy <- match.arg(parallel_strategy, c("groups", "tiles"))
    if (parallel_strategy == "tiles") {
        return(callNextMethod(sig, tiles,
            default_get_params = default_get_params,
            param_xy = param_xy,
            parallel_strategy = parallel_strategy,
            verbose = verbose,
            ...
        ))
    }

    checkmate::assert_list(default_get_params)
    param_xy <- match.arg(param_xy, c("x", "y"))

    .dmsg(.v = verbose, "[redispatch] step done. Route as", param_xy, "...")
    # default is no change
    sig <- as(sig, "token")
    # args list
    a <- list(tiles = tiles, verbose = verbose,
        parallel_strategy = parallel_strategy, ...)

    .dmsg(.v = verbose, .initial = "  ", plist = list(...))

    if (param_xy == "x") {
        a$get_params_x <- c(a$get_params_x, default_get_params)
        ns <- names(a$get_params_x)
        a$get_params_x <- a$get_params_x[!duplicated(ns)]
        a$callback_x <- a$callback_x %||% default_callback
        do.call(tileApply, c(list(x = sig), a))
    } else {
        a$get_params_y <- c(a$get_params_y, default_get_params)
        ns <- names(a$get_params_y)
        a$get_params_y <- a$get_params_y[!duplicated(ns)]
        a$callback_y <- a$callback_y %||% default_callback
        do.call(tileApply, c(list(y = sig), a))
    }
})

# helpers ####

# par groups / seq tiles
.tapp_par_groups <- function(
        x, y = NULL, tiles,
        setup_FUN = NULL,
        group_FUN = NULL,
        callback_x = NULL,
        callback_y = NULL,
        parallel_params,
        log,
        logpath,
        simplify = FALSE,
        verbose = NULL,
        ...) {
    ngroups <- length(tiles)
    if (log) {
        jid <- getTileworkJobID(advance = TRUE)
        .vmsg(.v = verbose, "logging as job", jid)
    }
    progressr::with_progress({
        p <- progressr::progressor(steps = ngroups)

        .future_fun <- function(group) {
            # logging ---- #
            conn <- NULL
            if (log) {
                conn <- .log_conn(log_dir = logpath, job_id = jid)
                on.exit(close(conn), add = TRUE)
                .log_write(conn, sprintf("[group %s] start", group))
            }
            # logging ---- #

            if (!is.null(callback_x)) {
                x <- callback_x(x)
            }
            if (!is.null(y) && !is.null(callback_y)) {
                y <- callback_y(y)
            }

            # worker setup steps (if needed)
            setup_out <- NULL
            if (!is.null(setup_FUN)) {
                ws_a <- list()
                nf_ws <- names(formals(setup_FUN))
                if (".GROUP" %in% nf_ws) ws_a$.GROUP <- group
                if (".X" %in% nf_ws) ws_a$.X <- x
                if (".Y" %in% nf_ws && !is.null(y)) ws_a$.Y <- y
                setup_out <- do.call(setup_FUN, ws_a)
            }

            pst_args <- list(
                x = x, y = y,
                tiles = tiles,
                group = group,
                setup_out = setup_out,
                log = log,
                logconn = conn,
                ...
            )
            gres <- do.call(.process_seq_tile, pst_args)

            # Apply group function if provided
            if (!is.null(group_FUN)) {
                a <- list(gres)
                nf <- names(formals(group_FUN))
                if (".GROUP" %in% nf) a$.GROUP <- group
                gres <- do.call(group_FUN, args = a)
            }

            # logging ---- #
            if (log) .log_write(conn, sprintf("[group %s] done", group))
            # logging ---- #

            p(message = sprintf("[group %s] done", group))
            return(gres)
        }

        parallel_params <- c(
            X = list(names(tiles)),
            FUN = .future_fun,
            parallel_params
        )

        group_results <- do.call(.par_lapply, parallel_params)

        if (simplify) {
            group_results <- unlist(group_results,
                recursive = FALSE, use.names = FALSE
            )
        } else {
            names(group_results) <- names(tiles)
        }

        group_results
    })
}

# seq groups / par tiles
.tapp_seq_groups <- function(
        tiles,
        group_FUN,
        parallel_params,
        log,
        logpath,
        simplify = FALSE,
        verbose = NULL,
        ...) {
    ngroups <- length(tiles)
    # allocate group results list
    group_results <- vector("list", length = ngroups)
    names(group_results) <- names(tiles)

    if (log) {
        jid <- getTileworkJobID(advance = TRUE)
        .vmsg(.v = verbose, "logging as job", jid)
        # make master directory for individual group jobs
        logpath <- file.path(logpath, jid)
        conn <- .log_conn(log_dir = logpath, job_id = jid)
        on.exit(close(conn), add = TRUE)
    }

    progressr::with_progress({
        p <- progressr::progressor(steps = ngroups)

        for (group in names(tiles)) {
            sjid <- "" # sub-job ID, set when logging
            # logging ---- #
            if (log) {
                .log_write(conn, sprintf("[group %s] start", group))
                sjid <- getTileworkJobID(advance = TRUE)
                .vmsg(.v = verbose,
                      sprintf("[group %s] logging as sub-job %s", group, sjid))
            }

            # logging ---- #

            gres <- .process_par_tile(
                tiles = tiles, group = group, log = log, logpath = logpath,
                parallel_params = parallel_params, jid = sjid, ...
            )

            # Apply group function if provided
            if (!is.null(group_FUN)) {
                a <- list(gres)
                nf <- names(formals(group_FUN))
                if (".GROUP" %in% nf) a$.GROUP <- group
                gres <- do.call(group_FUN, args = a)
            }
            group_results[[group]] <- gres # append

            # logging ---- #
            if (log) .log_write(conn, sprintf("[group %s] done", group))
            # logging ---- #

            p(message = sprintf("[group %s] done", group))
        }

        if (simplify) {
            group_results <- unlist(group_results,
                recursive = FALSE, use.names = FALSE
            )
        }
        return(group_results)
    })
}

.process_par_tile <- function(
        x, y = NULL, tiles, group,
        get_params_x = list(),
        get_params_y = list(),
        pad_y = NULL,
        FUN,
        log,
        logpath,
        jid = "",
        parallel_params,
        ...) {
    tiles$active <- group

    .future_fun <- function(i) {
        b <- tiles[i][[1L]]

        tile_idx <- attr(b, "tile")
        ij <- .tile_idx_to_ij(tiles[], tile_idx)
        tile_id <- sprintf("[group %s][tile %d]", group, tile_idx)


        # logging ---- #
        if (log) {
            # sub-job ID passed from master session
            conn <- .log_conn(log_dir = logpath, job_id = jid)
            on.exit(close(conn), add = TRUE)
            .log_write(conn, sprintf("%s start (row %d, col %d)",
                tile_id, ij[[1]], ij[[2]]
            ))
        }
        # logging ---- #

        gt_params_x <- c(list(x, tiles, i = i), get_params_x, list(...))
        tile_x <- do.call(getTile, gt_params_x)[[1L]] # returns as list
        if (!is.null(y)) {
            gt_params_y <- c(list(y, tiles, i = i, pad = pad_y), get_params_y, list(...))
            tile_y <- do.call(getTile, gt_params_y)[[1L]]
        }

        # Prepare function arguments
        a <- list(tile_x)
        if (!is.null(y)) a <- c(a, tile_y)
        nf <- names(formals(FUN))
        if (".I" %in% nf) a$.I <- tile_idx
        if (".TILE" %in% nf) a$.TILE <- b
        if (".R" %in% nf) a$.R <- ij[[1L]]
        if (".C" %in% nf) a$.C <- ij[[2L]]
        if (".GROUP" %in% nf) a$.GROUP <- group

        # Apply function
        results <- do.call(FUN, args = a)

        # logging ---- #
        if (log) .log_write(conn, sprintf("%s done", tile_id))
        # logging ---- #
        return(results)
    }

    parallel_params <- c(
        X = list(seq_along(tiles)),
        FUN = .future_fun,
        parallel_params
    )

    do.call(.par_lapply, parallel_params)
}

# group: group index (character name)
.process_seq_tile <- function(
        x, y = NULL, tiles, group,
        get_params_x = list(),
        get_params_y = list(),
        pad_y = NULL,
        FUN,
        setup_out = NULL,
        log,
        logconn, # conn opened and closed in calling function
        merge_read = FALSE,
        batch_size = NULL,
        ...) {
    if (merge_read) {
        return(.process_window_group(x = x, y = y, tiles = tiles,
            group = group, get_params_x = get_params_x,
            get_params_y = get_params_y, FUN = FUN, setup_out = setup_out,
            batch_size = batch_size, log = log, logconn = logconn))
    }
    tiles$active <- group
    results <- vector("list", length = length(tiles))

    gt_params_x <- c(list(x, tiles), get_params_x, list(...))
    if (!is.null(y)) {
        gt_params_y <- c(list(y, tiles, pad = pad_y), get_params_y, list(...))
    }

    for (i in seq_along(tiles)) {
        b <- tiles[i][[1L]]
        tile_idx <- attr(b, "tile")
        ij <- .tile_idx_to_ij(tiles[], tile_idx)

        # logging ---- #
        tile_id <- sprintf("[group %s][tile %d]", group, tile_idx)
        if (log) {
            .log_write(logconn, sprintf("%s start (row %d, col %d)",
                tile_id, ij[[1L]], ij[[2L]]
            ))
        }
        # logging ---- #

        # assign index to get
        gt_params_x$i <- i
        tile_x <- do.call(getTile, gt_params_x)[[1L]] # returns as list
        if (!is.null(y)) {
            gt_params_y$i <- i
            tile_y <- do.call(getTile, gt_params_y)[[1L]]
        }

        # Prepare function arguments
        a <- list(tile_x)
        if (!is.null(y)) a <- c(a, tile_y)
        nf <- names(formals(FUN))
        if (".I" %in% nf) a$.I <- tile_idx
        if (".TILE" %in% nf) a$.TILE <- b
        if (".R" %in% nf) a$.R <- ij[[1L]]
        if (".C" %in% nf) a$.C <- ij[[2L]]
        if (".GROUP" %in% nf) a$.GROUP <- group
        if (".SETUP_OUT" %in% nf) a$.SETUP_OUT <- setup_out

        # Apply function
        results[[i]] <- do.call(FUN, args = a)

        # logging ---- #
        if (log) .log_write(logconn, sprintf("%s done", tile_id))
        # logging ---- #
    }

    results
}

.check_merge_read <- function(merge_read, batch_size, parallel_strategy) {
    checkmate::assert_flag(merge_read)
    checkmate::assert_int(batch_size, lower = 1L, null.ok = TRUE)
    if (merge_read && parallel_strategy != "groups") {
        stop("[tileApply] `merge_read = TRUE` needs ",
            "`parallel_strategy = \"groups\"`", call. = FALSE)
    }
    invisible()
}

# merge_read: read the group's union window of `x` (and `y`) once, then call
# FUN per batch of tiles cut from it. See the "Window reads" docs section.
.process_window_group <- function(
        x, y = NULL, tiles, group,
        get_params_x = list(),
        get_params_y = list(),
        FUN,
        setup_out = NULL,
        batch_size = NULL,
        log,
        logconn) {
    x <- .window_source(x)
    if (!inherits(x, "SpatRaster")) {
        stop("[tileApply] `merge_read = TRUE` needs a SpatRaster `x`",
            call. = FALSE)
    }
    idx <- .group_tile_idx(tiles, group)
    if (length(idx) == 0L) return(list())
    b <- tileBounds(tiles@tp, i = idx, raster = x)
    if (colnames(b)[[1L]] != "col_min") {
        stop("[tileApply] `merge_read = TRUE` needs pixel tile bounds ",
            "(a pixelTilePlan, or a pointTilePlan with output = \"pixel\")",
            call. = FALSE)
    }
    wb <- .union_bounds(b, list(seq_along(idx)))[1L, ]

    # x window: read each needed layer once, then order/repeat them
    lyr <- get_params_x$lyr
    pick <- NULL
    if (!is.null(lyr)) {
        u <- unique(lyr)
        x <- x[[u]]
        pick <- match(lyr, u)
    }
    fill_x <- get_params_x$fill %||% NA
    win_x <- getBoundedData(x, wb, extend = TRUE, fill = fill_x, as = "array")
    if (!is.null(pick) && !identical(pick, seq_len(dim(win_x)[[3L]]))) {
        win_x <- win_x[, , pick, drop = FALSE]
    }

    # y window on the grid of x
    if (!is.null(y)) {
        y <- .window_source(y)
        if (inherits(y, c("SpatVector", "SpatVectorProxy"))) {
            fill_y <- get_params_y$background %||% 0L
            win_y <- getBoundedData(y, wb, template = x,
                field = get_params_y$field, background = fill_y)
        } else if (inherits(y, "SpatRaster")) {
            if (!isTRUE(terra::compareGeom(x, y, lyrs = FALSE, crs = FALSE,
                    stopOnError = FALSE))) {
                stop("[tileApply] with `merge_read = TRUE` a SpatRaster `y` ",
                    "must be on the grid of `x`", call. = FALSE)
            }
            fill_y <- get_params_y$fill %||% NA
            win_y <- getBoundedData(y, wb, extend = TRUE, fill = fill_y,
                as = "array")
        } else {
            stop("[tileApply] with `merge_read = TRUE`, `y` must be a ",
                "SpatVector or SpatRaster", call. = FALSE)
        }
    }

    n <- length(idx)
    bs <- batch_size %||% n
    starts <- seq(1L, n, by = bs)
    nf <- names(formals(FUN))
    res <- vector("list", length(starts))
    for (s in seq_along(starts)) {
        k <- starts[[s]]:min(starts[[s]] + bs - 1L, n)
        bk <- b[k, , drop = FALSE]
        batch_id <- sprintf("[group %s][batch %d]", group, s)
        if (log) {
            .log_write(logconn, sprintf("%s start (%d tiles)", batch_id,
                length(k)))
        }
        a <- list(cutTiles(win_x, wb, bk, fill = fill_x))
        if (!is.null(y)) a <- c(a, list(cutTiles(win_y, wb, bk, fill = fill_y)))
        if (".I" %in% nf) a$.I <- idx[k]
        if (".TILE" %in% nf) a$.TILE <- bk
        if (".GROUP" %in% nf) a$.GROUP <- group
        if (".SETUP_OUT" %in% nf) a$.SETUP_OUT <- setup_out
        res[[s]] <- do.call(FUN, args = a)
        if (log) .log_write(logconn, sprintf("%s done", batch_id))
    }
    res
}

# data for a window read: unwrap a token and packed terra objects
.window_source <- function(x) {
    if (methods::is(x, "token")) x <- x[]
    if (inherits(x, c("PackedSpatRaster", "PackedSpatVector"))) {
        x <- terra::unwrap(x)
    }
    x
}

# tile indices (into the plan) of one group of a tileGroup
.group_tile_idx <- function(tiles, group) {
    g <- tiles@groups[[group]]
    if (.is_ij_group(g)) {
        ij <- expand.grid(g[[2L]], g[[1L]]) # j/i switch: row-major
        g <- .ij_to_tile_idx(tiles@tp, ij$Var2, ij$Var1)
    }
    as.integer(g)
}
