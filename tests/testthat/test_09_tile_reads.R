# Value-level tests for tile reads: extend side, fully-outside tiles,
# symmetric pixel padding, `lyr` and layer subsets through tileApply(), and
# raster orientation when tileApply() reopens a SpatRaster.

# 10 rows x 8 cols, value = (row - 1) * 8 + col, 2 layers (layer 2 = -value)
.read_test_raster <- function() {
    v <- seq_len(80)
    r <- c(
        terra::rast(nrows = 10, ncols = 8, extent = c(0, 8, 0, 10), vals = v),
        terra::rast(nrows = 10, ncols = 8, extent = c(0, 8, 0, 10), vals = -v)
    )
    names(r) <- c("a", "b")
    r
}

# expected values (layer 1) for pixel bounds, NA outside the 10 x 8 raster
.expected_window <- function(b) {
    rows <- b[[3L]]:b[[4L]]
    cols <- b[[1L]]:b[[2L]]
    m <- outer(rows, cols, function(i, j) (i - 1) * 8 + j)
    m[rows < 1 | rows > 10, ] <- NA
    m[, cols < 1 | cols > 8] <- NA
    m
}

.as_mat <- function(r, lyr = 1L) {
    terra::as.matrix(r[[lyr]], wide = TRUE)
}

describe("getBoundedData extend", {
    r <- .read_test_raster()

    test_that("pads on the side where the bounds leave the raster", {
        cases <- list(
            left   = c(-1, 3, 4, 6),
            right  = c(6, 10, 4, 6),
            top    = c(3, 5, -1, 3),
            bottom = c(3, 5, 8, 12),
            all    = c(-1, 10, -2, 12)
        )
        for (nm in names(cases)) {
            b <- cases[[nm]]
            out <- getBoundedData(r, b, extend = TRUE)
            expect_equal(dim(out)[1:2],
                as.integer(c(b[[4L]] - b[[3L]] + 1, b[[2L]] - b[[1L]] + 1)),
                info = nm)
            expect_equal(unname(.as_mat(out)), .expected_window(b), info = nm)
            expect_equal(unname(.as_mat(out, 2L)), -.expected_window(b),
                info = nm)
        }
    })

    test_that("extended raster sits on the grid of the source", {
        b <- c(-1, 3, -1, 3)
        out <- getBoundedData(r, b, extend = TRUE)
        expect_equal(.ext_to_num_vec(terra::ext(out)), c(-2, 3, 7, 12))
    })

    test_that("fill value is used", {
        out <- getBoundedData(r, c(7, 9, 1, 1), extend = TRUE, fill = 0)
        expect_equal(unname(.as_mat(out)), matrix(c(7, 8, 0), nrow = 1))
    })

    test_that("bounds fully outside return an all-fill raster", {
        b <- c(20, 24, -5, -3)
        out <- getBoundedData(r, b, extend = TRUE, fill = 7)
        expect_s4_class(out, "SpatRaster")
        expect_equal(dim(out), c(3, 5, 2))
        expect_equal(names(out), names(r))
        expect_equal(terra::res(out), terra::res(r))
        expect_equal(.ext_to_num_vec(terra::ext(out)), c(19, 24, 13, 16))
        expect_true(all(terra::values(out) == 7))

        out_na <- getBoundedData(r, b, extend = TRUE)
        expect_true(all(is.na(terra::values(out_na))))
    })

    test_that("bounds fully outside without extend return NULL", {
        expect_null(getBoundedData(r, c(20, 24, 1, 3)))
        expect_null(getBoundedData(r, c(1, 3, 11, 12)))
    })
})

describe("pixelTilePlan padding", {
    test_that("padding is symmetric", {
        tp <- pixelTilePlan(c(100, 100), 20, 20)
        expect_identical(tp[2, 2][[1]][1:4], c(21L, 40L, 21L, 40L))
        expect_identical((tp + 3)[2, 2][[1]][1:4], c(18L, 43L, 18L, 43L))
        expect_identical((tp - 2)[2, 2][[1]][1:4], c(23L, 38L, 23L, 38L))
        expect_identical((tp + 3)[1][[1]][1:4], c(-2L, 23L, -2L, 23L))
    })

    test_that("padded tile values are centred on the unpadded tile", {
        r <- .read_test_raster()
        tp <- pixelTilePlan(c(10, 8), 4, 5) + 1L
        out <- getTile(r, tp, i = 1, j = 1, extend = TRUE)[[1]]
        expect_equal(unname(.as_mat(out)), .expected_window(c(0, 5, 0, 6)))
    })

    test_that("centroids do not move with padding", {
        tp <- pixelTilePlan(c(100, 100), 20, 20)
        expect_equal(centroids(tp + 3), centroids(tp))
    })
})

describe("getTile defaults", {
    test_that("i = NULL gets all tiles", {
        r <- .read_test_raster()
        tp <- pixelTilePlan(c(10, 8), 4, 5)
        all_tiles <- getTile(r, tp)
        expect_length(all_tiles, length(tp))
        expect_equal(unname(.as_mat(all_tiles[[4]])),
            unname(.as_mat(getTile(r, tp, i = 4)[[1]])))
        expect_length(getTile(r, tp, j = 2), nrow(tp))
    })
})

describe("pointTilePlan spatial -> pixel bounds", {
    test_that("match the per-centre rule", {
        tp <- pointTilePlan(input = "spatial", output = "pixel")
        xy <- cbind(c(0.5, 3.2, 7.9, -2, 12), c(9.5, 4.1, 0.2, 5, -3))
        tp$coords <- xy
        tp$width <- 3
        tp$height <- 3
        tp$rast_dims <- c(10, 8)
        tp$extent <- c(0, 8, 0, 10)
        got <- do.call(rbind, lapply(tp[], function(b) b[1:4]))
        col <- floor(xy[, 1]) + 1
        row <- floor(10 - xy[, 2]) + 1
        expect_equal(got, cbind(col - 1, col + 1, row - 1, row + 1),
            ignore_attr = TRUE)
    })
})

describe("tileApply reopening a SpatRaster", {
    r <- .read_test_raster()
    r <- c(r, r[[1]] * 100)
    names(r) <- c("a", "b", "c")
    f <- tempfile(fileext = ".tif")
    terra::writeRaster(r, f, overwrite = TRUE)
    on.exit(unlink(f), add = TRUE)
    rf <- terra::rast(f)

    tp <- pixelTilePlan(c(10, 8), 5, 4)
    tile_vals <- function(tile) unname(terra::values(tile))
    expected <- function(x, lyr = NULL) {
        lapply(getTile(x, tp, lyr = lyr), tile_vals)
    }
    flat <- function(res) unlist(res, recursive = FALSE)

    test_that("lyr is applied once on the iterator path", {
        iter <- tileIterator(tp, batch_size = 2)
        res <- tileApply(rf, tiles = iter,
            FUN = function(batch) lapply(batch, function(t) unname(terra::values(t))),
            get_params_x = list(lyr = c(2, 3)))
        expect_equal(flat(res), expected(rf, c(2, 3)))

        iter <- tileIterator(tp, batch_size = 2)
        res <- tileApply(rf, tiles = iter,
            FUN = function(batch) lapply(batch, function(t) unname(terra::values(t))),
            get_params_x = list(lyr = 3))
        expect_equal(flat(res), expected(rf, 3))
    })

    test_that("lyr is applied once on the tileGroup paths", {
        tg <- tileGroup(tp, groups = list(g1 = 1:2, g2 = 3:4))
        for (strategy in c("groups", "tiles")) {
            res <- tileApply(rf, tiles = tg, parallel_strategy = strategy,
                FUN = function(tile) unname(terra::values(tile)),
                get_params_x = list(lyr = c(2, 3)))
            expect_equal(unname(flat(res)), expected(rf, c(2, 3))[1:4],
                info = strategy)
        }
    })

    test_that("a layer subset stays a layer subset", {
        sub <- rf[[c(3, 1)]]
        res <- tileApply(sub, tiles = tp, FUN = tile_vals)
        expect_equal(res, expected(sub))
        expect_equal(ncol(res[[1]]), 2L)

        # lyr indexes the layers of the subset
        res <- tileApply(sub, tiles = tp, FUN = tile_vals,
            get_params_x = list(lyr = 2))
        expect_equal(res, expected(rf, 1))

        iter <- tileIterator(tp, batch_size = 3)
        res <- tileApply(sub, tiles = iter,
            FUN = function(batch) lapply(batch, function(t) unname(terra::values(t))))
        expect_equal(flat(res), expected(sub))

        tg <- tileGroup(tp, groups = list(g1 = 1:2))
        for (strategy in c("groups", "tiles")) {
            res <- tileApply(sub, tiles = tg, parallel_strategy = strategy,
                FUN = function(tile) unname(terra::values(tile)))
            expect_equal(unname(flat(res)), expected(sub)[1:2], info = strategy)
        }
    })

    test_that("a raster opened flipped is reread in the same orientation", {
        # a VRT without a geotransform reads like an image without
        # georeferencing: terra flips it unless noflip = TRUE
        vrt <- tempfile(fileext = ".vrt")
        on.exit(unlink(vrt), add = TRUE)
        writeLines(sprintf(paste0(
            "<VRTDataset rasterXSize=\"8\" rasterYSize=\"10\">",
            "<VRTRasterBand dataType=\"Float32\" band=\"1\"><SimpleSource>",
            "<SourceFilename relativeToVRT=\"0\">%s</SourceFilename>",
            "<SourceBand>1</SourceBand></SimpleSource></VRTRasterBand>",
            "</VRTDataset>"), f), vrt)
        flipped <- suppressWarnings(terra::rast(vrt, noflip = FALSE))
        upright <- suppressWarnings(terra::rast(vrt, noflip = TRUE))
        skip_if_not(isTRUE(terra::is.flipped(flipped)))
        expect_false(isTRUE(all.equal(
            terra::values(flipped), terra::values(upright))))

        for (x in list(flipped, upright)) {
            res <- suppressWarnings(tileApply(x, tiles = tp, FUN = tile_vals))
            expect_equal(res, expected(x))
        }
    })
})
