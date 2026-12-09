# tilework (development version)

## Bounded memory for raster processing (1.0.0.9007)

* `rasterApply()` reads a block one layer at a time into one preallocated matrix and writes it in slices of `getOption("tilework.write_slice_mb", 64)` MB. terra's `readValues()` on many layers held a double copy of all of them (~13x an integer block) and `writeValues()` converts what it gets to doubles in one piece, so peak memory followed neither `memory_gb` nor the image.
* Output is band-interleaved by default (`INTERLEAVE=BAND` in `gdal`): reading some layers of a pixel-interleaved file decompresses all of them (per-cell means over 31 layers: 290 s pixel- vs 36 s band-interleaved).
* While it runs, `rasterApply()` bounds GDAL's block cache to `getOption("tilework.gdal_cache_mb", 512)` MB (GDAL's default is 5% of RAM per process) and decodes with `GDAL_NUM_THREADS = getOption("tilework.gdal_threads", "ALL_CPUS")` unless that is set; DEFLATE uses all CPUs. Block ranges skip their NA-free copy; in-range blocks cast to an integer datatype in one copy.
* `memory_gb` defaults to 1 (was 4).
* I/O is planned from the input's file layout, reported by `dry_run` (`io`) and overridable:
  * `read = "auto"` reads one layer at a time when layers are stored apart (band-interleaved, one page or file per layer, VRTs of those) and all layers in one read when they share tiles (pixel-interleaved, e.g. RGB) or the raster is in memory. A 31-layer pixel-interleaved image: 71 s by block vs 247 s by layer.
  * Stream blocks are whole multiples of the source's tile height when the budget allows; tiles that alignment shortens widen instead. VRTs report their sources' tile size.
  * `route = "auto"` takes the tiles route when a stream run would need a GDAL cache larger than `memory_gb` (a row of source and output tiles on a wide image); one worker reuses one reader across tiles. A 2048 x 44643 x 33 strip of a COMET slide: tiles 111 s / 1.1 GB (4 workers 53 s / ~3.4 GB in total) vs a forced stream 119 s / 4.6 GB.
  * GDAL's cache is sized to what a stream run needs (at least `tilework.gdal_cache_mb`) and set in every worker; threads (`tilework.gdal_threads`) are shared among tile workers. `NUM_THREADS` is no longer in the default `gdal` but added from the plan unless given.
* On a 33-channel 8192 x 8192 COMET core, autofluorescence subtraction went from 220 s and a 13.7 GB peak footprint to 82 s and 1.0 GB for the whole process (`memory_gb = 4`: 73 s, 1.8 GB; the mifr prototype: 79 s, 1.15 GB).

## Automatic route (1.0.0.9007)

* `rasterApply(route = "auto")` without a `filename` picks the `"tiles"` route only when there is more than one parallel worker and the image has at least `getOption("tilework.tiles_min_px", 15e6)` pixels, else `"stream"`. Both routes are bounded by `memory_gb`; tiles only pay off in parallel. A given `filename` or `route` still decides.
* `rasterApply(dry_run = TRUE)` returns the plan (route and why, workers, pixels, blocks, output file) without reading or writing.

## Building blocks for callers (1.0.0.9006)

* `rasterSpec()` / `rasterFromSpec()` describe and reopen a `SpatRaster` in another session (files, orientation, layer subset, extent, names; in-memory rasters packed). `rasterFromSpec()` needs only terra, so model workers that cannot load more than tilework use it. tileApply's worker callbacks and `rasterApply()` use the same code.
* `pixelOp` fields read with `$` (`op$name`, `op$pad`, ...).
* `token()` constructs the `token` wrapper used to steer `tileApply()` dispatch.
* `pointTileApply()` cuts tiles centred on the points of a pixel `pointTilePlan()`, each with the mask of its own polygon, one window read per block of tiles.
* `rasterApply()` plans its blocks with `pixelTilePlan()` and reads them with the shared pixel window reader (borders replicated).

## Raster processing (1.0.0.9005)

* `rasterApply()` runs a chain of pixel operations over a raster out of core and writes the result: one streamed GeoTIFF (`"stream"`, row blocks sized to `memory_gb`) or one GeoTIFF per tile plus a VRT (`"tiles"`, tiles also kept within `memory_gb`, divided among workers through `parallel_params`); a failing step leaves no half-written file. The chain is fused (each block is read once and written once), every block gets the chain's halo on all four sides with replicated edges, and ops may request a global statistics pass, so results do not depend on the route, block size or worker count. Statistics from one call can be passed to another to process a second image identically.
* `pixelOp()` defines an operation (`kernel(v, ctx)` on a pixels x layers block, `shape`, `pad`, optional `stats = list(map, reduce)`, `mem`); `pixelOpLayers()` restricts one to named layers. Ported from the mifr prototype's engine.

## Window reads in tileApply (1.0.0.9004)

* `tileApply()` on a `tileGroup` gains `merge_read = TRUE` (with `batch_size`): each group is read in one window and `FUN` is called on batches of tiles cut from it (`FUN(tiles_x, tiles_y, .I, .TILE, ...)`), with the usual parallel backends, worker reopening, setup and logging. A `SpatVector` `y` gives label tiles on the grid of `x`. A `token` passes in-memory data as is (sequential plans). Use it with `blockGroup()`.

* Parallel backend `method = "sequential"` (in `parallel_params` or `setTileworkParMethod()`): `lapply()` in the calling session, whatever the future plan. Unlike a sequential future plan it does not serialise globals or attach the packages they come from (which put `future` on the search path, where `future::getExpression()` masks other packages' `getExpression()`).

### Fixes

* `tileApply()` on a `tileGroup` with a `SpatRaster`, `SpatVector` or file path input now honours `parallel_strategy = "tiles"`. The strategy was dropped while reopening inputs, so these calls always ran with `"groups"` (and the `"tiles"` branch ran the apply a second time). The `"tiles"` strategy also no longer fails with `object 'sjid' not found` when `log = FALSE`.

## Window tiles (1.0.0.9002)

Primitives for cutting many fixed-size tiles (e.g. centred on cells) from large rasters with one read per block of tiles instead of one per tile:

* `tileBounds()` returns the bounds of many tiles as one `n x 4` matrix (padding applied), vectorised for `pointTilePlan` (all `input`/`output` modes) and `pixelTilePlan`. Its `raster` argument supplies the dims and extent a `pointTilePlan` needs to convert between spatial and pixel bounds.
* `getBoundedData()` on a `SpatRaster` with pixel bounds gains `as = "array"`: the window is read with `terra::readValues()` into a `rows x cols x layers` array, padded with `fill` past the image with `extend = TRUE`, keeping integer storage for integer files.
* `getBoundedData()` on a `SpatVector` (or a `SpatVectorProxy`) with pixel bounds and a `template` raster rasterises the geometries in that window onto the template's grid: an integer label matrix covering the full bounds.
* `cutTiles()` cuts equal-sized tiles from such a window into an `n x height x width x layers` array.
* `blockGroup()` groups the tiles of a plan by the block their centre falls in, as a `tileGroup`, and `groupBounds()` returns each group's union bounds: the window to read for it.
* `dev/bench_window_tiles.R` benchmarks this path against per-tile reads.

## Tile read fixes (1.0.0.9001)

* `getBoundedData()` with a `SpatRaster`, pixel bounds and `extend = TRUE` now fills on the side where the bounds leave the raster. Bounds above the raster were filled below it, and the reverse.
* `getBoundedData()` with pixel bounds entirely outside a `SpatRaster` no longer errors: with `extend = TRUE` it returns an all-`fill` raster of the requested size on the raster's grid, and with `extend = FALSE` it returns `NULL`.
* Padding a `pixelTilePlan` now grows each tile by the pad on all four sides. It used to shift the tile instead, so `(pixelTilePlan(c(100, 100), 20, 20) + 3)[2, 2]` gave rows and columns 21 to 46 instead of 18 to 43. Padded bounds may be below 1 or beyond the image, which `getBoundedData()` clips or, with `extend = TRUE`, fills. `centroids()` of a padded `pixelTilePlan` no longer move with the pad.
* `tileApply()` with a `tileIterator` or `tileGroup` applies `lyr` (from `get_params_x`/`get_params_y`) once. It was applied twice, so `lyr = c(2, 3)` returned one layer and `lyr = 3` failed.
* `tileApply()` on a `SpatRaster` that is a subset or reordering of its file's layers (e.g. `r[[c(3, 1)]]`) keeps those layers when it reopens the file on workers. It used to read every layer of the file. `lyr` then indexes the layers of that `SpatRaster`.
* `tileApply()` reopens a `SpatRaster` in the orientation it was opened with: an image without georeferencing opened with terra's default `noflip = FALSE` is no longer reread the other way up. `getTile()` on a file path gains `noflip` and `src_lyr` for this.
* `getTile()` on a `tilePlan` with `i = NULL` (the default) gets all tiles instead of failing.
* Spatial-input, pixel-output `pointTilePlan` bounds convert only the requested centre. Building the bounds of all tiles was quadratic in the number of points (100,000 tiles: 130 s, now 2 s).

* `quadtreePlan()` without `tiles` no longer fails when the data's extent has zero width or height (a single point, or points all on one line): it starts from one tile, and a spatial `tilePlan` over such an extent lays its tiles along the other side. Other extents plan as before.
* Outer edges of the last row and column of a spatial `tilePlan` (also in `as.polygons()` and `intersect()` with a `SpatVector`) are set to the plan extent maximum, so data on the top and right extent edges is included in tiles.
* `tileApply()` with a `tileIterator` no longer fails with `argument "X" is missing` when the parallel backend has more than one worker.

# tilework 1.0.0

* Initial CRAN release.
