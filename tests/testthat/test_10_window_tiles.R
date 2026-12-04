# Window tile primitives: tileBounds(), getBoundedData(as = "array"),
# getBoundedData(<SpatVector>, template = ), cutTiles(), blockGroup(),
# groupBounds().

.win_raster <- function(nr = 60, nc = 50, nl = 3, seed = 1) {
    set.seed(seed)
    r <- terra::rast(nrows = nr, ncols = nc, nlyrs = nl,
        extent = c(100, 100 + nc * 2, 0, nr * 2))
    terra::values(r) <- sample.int(255L, nr * nc * nl, replace = TRUE)
    r
}

.bounds_list_to_mat <- function(bl) {
    do.call(rbind, lapply(bl, function(b) {
        if (inherits(b, "SpatExtent")) b <- .ext_to_num_vec(b)
        as.numeric(b[1:4])
    }))
}

describe("tileBounds", {
    test_that("equals rbind of tiles[i] for all pointTilePlan modes", {
        set.seed(2)
        xy_s <- cbind(runif(40, 90, 210), runif(40, -10, 130))
        xy_p <- cbind(sample(-5:60, 40, TRUE), sample(-5:70, 40, TRUE))
        for (input in c("spatial", "pixel")) {
            for (output in c("spatial", "pixel")) {
                for (wd in c(7, 8)) {
                    tp <- pointTilePlan(input = input, output = output)
                    tp$coords <- if (input == "spatial") xy_s else xy_p
                    tp$width <- wd
                    tp$height <- wd + 2
                    tp$rast_dims <- c(60, 50)
                    tp$extent <- c(100, 200, 0, 120)
                    for (pad in c(0, 3)) {
                        tpp <- tp + pad
                        info <- paste(input, output, wd, pad)
                        expect_equal(tileBounds(tpp),
                            .bounds_list_to_mat(tpp[]),
                            ignore_attr = TRUE, info = info)
                        expect_equal(tileBounds(tpp, i = c(5, 2)),
                            .bounds_list_to_mat(tpp[c(5, 2)]),
                            ignore_attr = TRUE, info = info)
                        expect_identical(colnames(tileBounds(tpp)),
                            if (output == "pixel") {
                                c("col_min", "col_max", "row_min", "row_max")
                            } else {
                                c("xmin", "xmax", "ymin", "ymax")
                            })
                    }
                }
            }
        }
    })

    test_that("raster fills rast_dims and extent", {
        r <- .win_raster()
        tp <- pointTilePlan(input = "spatial", output = "pixel")
        tp$coords <- cbind(c(101, 150, 199), c(1, 60, 119))
        tp$width <- 5
        expect_error(tileBounds(tp), "image dims")
        tp2 <- tp
        tp2$rast_dims <- dim(r)[1:2]
        tp2$extent <- terra::ext(r)
        expect_equal(tileBounds(tp, raster = r), tileBounds(tp2))
        expect_equal(tileBounds(tp, raster = r)[1, ], c(
            col_min = -1, col_max = 3, row_min = 58, row_max = 62))
    })

    test_that("pixelTilePlan and fallback plans", {
        px <- pixelTilePlan(c(95, 70), 20, 30) + 2
        expect_equal(tileBounds(px), .bounds_list_to_mat(px[]),
            ignore_attr = TRUE)
        expect_equal(tileBounds(px, i = 7:3), .bounds_list_to_mat(px[7:3]),
            ignore_attr = TRUE)

        sp <- spatialTilePlan(ext = c(0, 10, 0, 10), n = 9) + 0.5
        b <- tileBounds(sp)
        expect_equal(b, .bounds_list_to_mat(sp[]), ignore_attr = TRUE)
        expect_identical(colnames(b), c("xmin", "xmax", "ymin", "ymax"))
    })

    test_that("is fast for many points", {
        skip_on_cran()
        tp <- pointTilePlan(input = "spatial", output = "pixel")
        tp$coords <- cbind(runif(1e5, 0, 5000), runif(1e5, 0, 5000))
        tp$width <- 449
        tp$rast_dims <- c(5000, 5000)
        tp$extent <- c(0, 5000, 0, 5000)
        t <- system.time(b <- tileBounds(tp))[["elapsed"]]
        expect_equal(nrow(b), 1e5)
        expect_lt(t, 2)
    })
})

describe("getBoundedData as array", {
    r <- .win_raster()
    f <- tempfile(fileext = ".tif")
    terra::writeRaster(r, f, datatype = "INT2U", overwrite = TRUE)
    on.exit(unlink(f), add = TRUE)
    rf <- terra::rast(f)

    test_that("equals as.array(crop()) inside the image", {
        for (x in list(r, rf)) {
            for (b in list(c(1, 50, 1, 60), c(3, 17, 40, 41), c(50, 50, 1, 1))) {
                e <- terra::ext(x, cells = terra::cellFromRowCol(x,
                    b[3:4], b[1:2]))
                ref <- terra::as.array(terra::crop(x, e))
                got <- getBoundedData(x, b, as = "array")
                expect_equal(got, ref, ignore_attr = TRUE)
                expect_equal(dim(got), dim(ref))
            }
        }
    })

    test_that("keeps integer storage for integer files", {
        expect_type(getBoundedData(rf, c(1, 5, 1, 5), as = "array"), "integer")
        expect_type(getBoundedData(rf, c(-1, 5, 1, 5), as = "array",
            extend = TRUE, fill = 255), "integer")
        expect_type(getBoundedData(rf, c(-1, 5, 1, 5), as = "array",
            extend = TRUE, fill = 0.5), "double")
    })

    test_that("extend pads with fill, otherwise the in-image part", {
        b <- c(-2, 4, 57, 63)
        a <- getBoundedData(rf, b, as = "array", extend = TRUE, fill = 0)
        expect_equal(dim(a), c(7, 7, 3))
        ref <- terra::as.array(getBoundedData(rf, b, extend = TRUE, fill = 0))
        expect_equal(a, ref, ignore_attr = TRUE)

        a2 <- getBoundedData(rf, b, as = "array")
        expect_equal(dim(a2), c(4, 4, 3))
        expect_equal(a2, a[1:4, 4:7, ], ignore_attr = TRUE)

        out <- getBoundedData(rf, c(60, 64, 1, 2), as = "array", extend = TRUE)
        expect_equal(dim(out), c(2, 5, 3))
        expect_true(all(is.na(out)))
        expect_null(getBoundedData(rf, c(60, 64, 1, 2), as = "array"))
    })
})

describe("cutTiles", {
    test_that("cuts tiles and fills outside the window", {
        m <- matrix(1:100, 10, 10, byrow = TRUE)
        b <- rbind(c(1, 3, 1, 3), c(5, 7, 2, 4), c(9, 11, 9, 11))
        out <- cutTiles(m, c(1, 10, 1, 10), b, fill = 0L)
        expect_identical(dim(out), c(3L, 3L, 3L))
        expect_identical(out[1, , ], m[1:3, 1:3])
        expect_identical(out[2, , ], m[2:4, 5:7])
        expect_identical(out[3, , ], rbind(c(89L, 90L, 0L),
            c(99L, 100L, 0L), c(0L, 0L, 0L)))
        expect_true(is.na(cutTiles(m, c(1, 10, 1, 10), b)[3, 3, 3]))

        a <- array(as.numeric(1:60), c(4, 5, 3))
        out <- cutTiles(a, c(11, 15, 21, 24), c(12, 13, 22, 24))
        expect_identical(dim(out), c(1L, 3L, 2L, 3L))
        expect_identical(out[1, , , ], a[2:4, 2:3, ])
    })

    test_that("checks its inputs", {
        m <- matrix(1:100, 10, 10)
        expect_error(cutTiles(m, c(1, 9, 1, 10), c(1, 3, 1, 3)), "dims")
        expect_error(cutTiles(m, c(1, 10, 1, 10),
            rbind(c(1, 3, 1, 3), c(1, 4, 1, 3))), "same width")
    })
})

describe("blockGroup + window read + cutTiles", {
    r <- .win_raster()
    f <- tempfile(fileext = ".tif")
    terra::writeRaster(r, f, datatype = "INT2U", overwrite = TRUE)
    on.exit(unlink(f), add = TRUE)
    rf <- terra::rast(f)

    # centres in, on the edges of, and outside the image
    set.seed(3)
    e <- .ext_to_num_vec(terra::ext(r))
    xy <- rbind(
        cbind(runif(60, e[1], e[2]), runif(60, e[3], e[4])),
        cbind(c(e[1], e[2] - 0.01, e[1], e[2] - 0.01),
            c(e[3], e[4], e[4], e[3])),
        cbind(c(e[1] - 30, e[2] + 30, 150), c(60, 60, e[4] + 40))
    )

    per_tile <- function(x, b, fill) {
        lapply(seq_len(nrow(b)), function(k) {
            terra::as.array(getBoundedData(x, b[k, ], extend = TRUE,
                fill = fill))
        })
    }

    for (wd in c(7, 8)) {
        test_that(paste("equals per-tile reads, width", wd), {
            tp <- pointTilePlan(input = "spatial", output = "pixel")
            tp$coords <- xy
            tp$width <- wd
            tp <- tp + 1L
            b <- tileBounds(tp, raster = rf)
            tg <- blockGroup(tp, block = 16, raster = rf)
            wb <- groupBounds(tg, raster = rf)
            expect_equal(sort(unlist(tg@groups, use.names = FALSE)),
                seq_len(nrow(xy)))
            expect_equal(unname(wb),
                unname(as.matrix(tg@metadata[, colnames(b)])))

            for (fill in list(NA, 0)) {
                ref <- per_tile(rf, b, fill)
                for (g in seq_along(tg@groups)) {
                    idx <- tg@groups[[g]]
                    win <- getBoundedData(rf, wb[g, ], extend = TRUE,
                        fill = fill, as = "array")
                    tl <- cutTiles(win, wb[g, ], b[idx, , drop = FALSE])
                    for (k in seq_along(idx)) {
                        expect_equal(tl[k, , , ], ref[[idx[k]]],
                            ignore_attr = TRUE)
                    }
                }
            }
        })
    }

    test_that("blocks follow the documented rule", {
        tp <- pixelTilePlan(c(100, 100), 10, 10)
        tg <- blockGroup(tp, block = 25)
        expect_identical(names(tg@groups),
            c("r0_c0", "r0_c1", "r0_c2", "r0_c3", "r1_c0", "r1_c1",
                "r1_c2", "r1_c3", "r2_c0", "r2_c1", "r2_c2", "r2_c3",
                "r3_c0", "r3_c1", "r3_c2", "r3_c3"))
        # tile 3: cols 21-30, centre 25.5, (25.5 - 1) / 25 < 1; tile 4: 35.5
        expect_identical(tg@groups[["r0_c0"]], c(1:3, 11:13, 21:23))
        expect_identical(tg@groups[["r0_c1"]], c(4:5, 14:15, 24:25))
        expect_equal(sum(lengths(tg@groups)), length(tp))
    })
})

describe("getBoundedData masks", {
    r <- .win_raster()
    set.seed(4)
    pts <- terra::vect(cbind(runif(25, 95, 205), runif(25, -5, 125)))
    polys <- terra::buffer(pts, width = runif(25, 1, 9))
    polys$id <- seq_len(25) * 10L

    tile_ref <- function(b, field) {
        tmpl <- terra::rast(terra::ext(.px_bounds_to_ext(r, b)),
            nrows = b[4] - b[3] + 1, ncols = b[2] - b[1] + 1)
        v <- if (is.null(field)) seq_len(nrow(polys)) else polys[[field, drop = TRUE]]
        lr <- terra::rasterize(polys, tmpl, field = v, background = 0)
        unname(terra::as.matrix(lr, wide = TRUE))
    }

    test_that("window labels equal per-tile rasterize", {
        tp <- pointTilePlan(input = "spatial", output = "pixel")
        tp$coords <- rbind(terra::crds(pts), cbind(c(90, 210), c(-8, 130)))
        tp$width <- 9
        b <- tileBounds(tp, raster = r)
        tg <- blockGroup(tp, block = 20, raster = r)
        wb <- groupBounds(tg, raster = r)
        for (field in list(NULL, "id")) {
            for (g in seq_along(tg@groups)) {
                idx <- tg@groups[[g]]
                m <- getBoundedData(polys, wb[g, ], template = r,
                    field = field)
                expect_type(m, "integer")
                expect_equal(dim(m), c(wb[g, 4] - wb[g, 3] + 1,
                    wb[g, 2] - wb[g, 1] + 1))
                mt <- cutTiles(m, wb[g, ], b[idx, , drop = FALSE])
                for (k in seq_along(idx)) {
                    expect_equal(mt[k, , ], tile_ref(b[idx[k], ], field),
                        ignore_attr = TRUE)
                }
            }
        }
    })

    test_that("covers bounds past the image and uses background", {
        b <- c(-10, 5, -10, 5)
        m <- getBoundedData(polys, b, template = r, background = -1L)
        expect_equal(dim(m), c(16, 16))
        ref <- tile_ref(b, NULL)
        ref[ref == 0] <- -1
        expect_equal(m, ref, ignore_attr = TRUE)
        expect_true(all(getBoundedData(polys, c(500, 505, 1, 3),
            template = r) == 0L))
    })

    test_that("works with a SpatVectorProxy and field", {
        fv <- tempfile(fileext = ".gpkg")
        on.exit(unlink(fv), add = TRUE)
        terra::writeVector(polys, fv)
        pv <- terra::vect(fv, proxy = TRUE)
        b <- c(10, 30, 20, 45)
        expect_equal(getBoundedData(pv, b, template = r, field = "id"),
            getBoundedData(polys, b, template = r, field = "id"))
        expect_error(getBoundedData(pv, b, template = r), "field")
    })
})

describe("tileApply(merge_read = TRUE)", {
    old <- options(tilework.warn_sequential = FALSE)
    on.exit(options(old), add = TRUE)
    set.seed(3)
    r <- terra::rast(nrows = 60, ncols = 80, nlyrs = 3, ext = c(0, 80, 0, 60),
        vals = sample.int(254L, 60 * 80 * 3, replace = TRUE))
    names(r) <- c("a", "b", "c")
    fr <- tempfile(fileext = ".tif")
    terra::writeRaster(r, fr, datatype = "INT1U")
    rf <- terra::rast(fr)
    xy <- cbind(c(2, 15.5, 40, 41, 79, 60, 33), c(1, 30, 30.2, 31, 59, 12, 50))
    tp <- pointTilePlan(input = "spatial", output = "pixel")
    tp$coords <- xy
    tp$width <- 7
    tg <- blockGroup(tp, block = 30, raster = rf)
    b <- tileBounds(tp, raster = rf)
    polys <- terra::buffer(terra::vect(xy, crs = ""), 2)
    polys$id <- seq_len(nrow(xy))

    # one layer at a time: terra's r[[c(3, 1, 3)]] does not read repeats
    ref_tile <- function(i, lyr = 1:3) {
        a <- lapply(lyr, function(l) getBoundedData(rf[[l]], b[i, ],
            extend = TRUE, fill = 0L, as = "array"))
        array(unlist(a), c(dim(a[[1L]])[1:2], length(lyr)))
    }

    test_that("tiles equal per-tile reads, batched, with .I and .TILE", {
        res <- tileApply(rf, tiles = tg, merge_read = TRUE, batch_size = 2L,
            get_params_x = list(lyr = c(3, 1, 3), fill = 0L), simplify = TRUE,
            FUN = function(tl, .I, .TILE) list(i = .I, t = tl, b = .TILE))
        expect_true(all(lengths(lapply(res, `[[`, "i")) <= 2L))
        seen <- unlist(lapply(res, `[[`, "i"))
        expect_setequal(seen, seq_len(nrow(xy)))
        for (bt in res) {
            expect_equal(bt$b, b[bt$i, , drop = FALSE])
            for (k in seq_along(bt$i)) {
                expect_equal(bt$t[k, , , ], ref_tile(bt$i[k], c(3, 1, 3)),
                    ignore_attr = TRUE)
            }
        }
    })

    test_that("y polygons give label tiles on the grid of x", {
        fv <- tempfile(fileext = ".gpkg")
        on.exit(unlink(fv), add = TRUE)
        terra::writeVector(polys, fv)
        res <- tileApply(rf, terra::vect(fv), tiles = tg, merge_read = TRUE,
            get_params_y = list(field = "id"), simplify = TRUE,
            FUN = function(tl, lab, .I) list(i = .I, lab = lab))
        for (bt in res) {
            for (k in seq_along(bt$i)) {
                ref <- getBoundedData(polys, b[bt$i[k], ], template = rf,
                    field = "id")
                expect_equal(bt$lab[k, , ], ref)
            }
        }
    })

    test_that("tokens pass in-memory data (sequential)", {
        res <- tileApply(as(r, "token"), as(polys, "token"), tiles = tg,
            merge_read = TRUE, simplify = TRUE,
            FUN = function(tl, lab, .I) list(i = .I, tl = tl, lab = lab))
        bt <- res[[1L]]
        expect_equal(bt$tl[1, , , ],
            getBoundedData(r, b[bt$i[1], ], extend = TRUE, as = "array"),
            ignore_attr = TRUE)
        expect_equal(bt$lab[1, , ],
            getBoundedData(polys, b[bt$i[1], ], template = r))
    })

    test_that("checks strategy and bounds", {
        expect_error(tileApply(rf, tiles = tg, merge_read = TRUE,
            parallel_strategy = "tiles", FUN = identity), "groups")
        sp <- tileGroup(spatialTilePlan(ext = c(0, 80, 0, 60), n = 4),
            groups = list(g = 1:4))
        expect_error(tileApply(as(r, "token"), tiles = sp, merge_read = TRUE,
            FUN = identity), "pixel tile bounds")
    })
})

test_that("tileGroup keeps parallel_strategy = 'tiles' and runs once", {
    old <- options(tilework.warn_sequential = FALSE)
    on.exit(options(old), add = TRUE)
    r <- terra::rast(nrows = 20, ncols = 20, vals = 1, ext = c(0, 20, 0, 20))
    f <- tempfile(fileext = ".tif")
    terra::writeRaster(r, f)
    tp <- tilePlan("spatial")
    ext(tp) <- c(0, 20, 0, 20)
    length(tp) <- 4
    tg <- tileGroup(tp, groups = list(a = 1:2, b = 3:4))
    cnt <- new.env()
    cnt$n <- 0L
    res <- tileApply(terra::rast(f), tiles = tg, parallel_strategy = "tiles",
        FUN = function(x) {
            cnt$n <- cnt$n + 1L
            1L
        })
    expect_identical(cnt$n, 4L)
    expect_named(res, c("a", "b"))
})

test_that("method = 'sequential' runs lapply without attaching packages", {
    r <- terra::rast(nrows = 20, ncols = 20, vals = 1, ext = c(0, 20, 0, 20))
    tp <- pointTilePlan(input = "spatial", output = "pixel")
    tp$coords <- cbind(c(5, 15), c(5, 15))
    tp$width <- 3
    tg <- blockGroup(tp, block = 10, raster = r)
    if ("package:future" %in% search()) detach("package:future")
    expect_silent(res <- tileApply(as(r, "token"), tiles = tg,
        merge_read = TRUE, simplify = TRUE,
        parallel_params = list(method = "sequential"),
        FUN = function(tl, .I) .I))
    expect_setequal(unlist(res), 1:2)
    expect_false("package:future" %in% search())
})

test_that("rasterSpec reopens disk and in-memory rasters exactly", {
    r <- terra::rast(nrows = 6, ncols = 8, nlyrs = 3, vals = seq_len(144))
    names(r) <- c("a", "b", "c")
    f <- tempfile(fileext = ".tif")
    terra::writeRaster(r, f)
    sub <- terra::rast(f)[[c(3, 1)]]
    names(sub) <- c("C", "A")
    terra::ext(sub) <- c(10, 18, 0, 6)
    s <- rasterSpec(sub)
    expect_null(s$packed)
    back <- rasterFromSpec(s)
    expect_equal(names(back), c("C", "A"))
    expect_equal(unname(as.vector(terra::ext(back))), c(10, 18, 0, 6))
    expect_equal(terra::values(back), terra::values(sub),
        ignore_attr = TRUE)
    m <- rasterSpec(r * 2)
    expect_false(is.null(m$packed))
    expect_equal(terra::values(rasterFromSpec(m)), terra::values(r * 2))
    expect_identical(environment(rasterFromSpec), baseenv())
    expect_s4_class(token(1), "token")
})

test_that("pointTileApply cuts tiles and per-tile masks", {
    r <- terra::rast(nrows = 40, ncols = 40, vals = seq_len(1600),
        ext = c(0, 40, 0, 40))
    xy <- cbind(c(10.5, 30.5, 2.5), c(20.5, 30.5, 2.5))
    p <- pointTilePlan(input = "spatial", output = "pixel", coords = xy,
        width = 5, height = 5)
    polys <- terra::buffer(terra::vect(xy), width = 1.6)
    polys$.idx <- 1:3
    res <- pointTileApply(r, p, function(tiles, masks, i) {
        list(i = i, centre = tiles[, 3, 3, 1], n = apply(masks, 1, sum))
    }, y = polys, field = ".idx", batch_size = 2L)
    i <- unlist(lapply(res, `[[`, "i"))
    centre <- unlist(lapply(res, `[[`, "centre"))[order(i)]
    expect_setequal(i, 1:3)
    expect_equal(centre, terra::extract(r, xy)[, 1])
    n <- unlist(lapply(res, `[[`, "n"))[order(i)]
    expect_true(all(n > 0 & n < 25))
    # without polygons: masks NULL
    res0 <- pointTileApply(r, p, function(tiles, masks, i) is.null(masks))
    expect_true(all(unlist(res0)))
})
