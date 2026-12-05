# Depth models

The app target includes the checked-in DepthAnythingV2SmallF16.mlpackage for live playback and Web Share. Run `./scripts/download_depth_anything_v2.sh` from the repository root to restore that resource if needed.

The **Bundle Depth Anything 3** build phase fetches the pinned 668 MB DA3 Mono Large Core ML package once, verifies all three file hashes, and compiles it into the app for photo and video exports. The download cache is under `$BUILD_DIR/StereoShiftDepthModels`. To pre-populate a build machine, run `scripts/bundle_depth_anything_v3.sh --fetch-only <cache-directory>` with that same directory.

2D exports use a 504 × 504 RGB input, preserve the source aspect ratio, and convert the model’s relative distance to 16-bit inverse depth before stereo rendering. Video exports run V3 on each frame and use the renderer’s per-video depth statistics. Spatial inputs already contain two views.
