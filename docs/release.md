# Cutting a release

A GitHub release carries one asset: the headless browser-server bundle
`sketerm-headless-<version>-linux-x86_64.tar.gz` (the MCP server, the daemon,
the CEF helper and the CEF runtime), what Docker images download instead of
compiling Sketerm. Its contents, install path and runtime packages are in
`dist/headless/README`, which ships inside it.

1. Commit everything the release needs. The bundle is built from HEAD, never
   from the worktree.
2. `dist/headless/build.sh OUTPUT_DIR` (needs Docker, no root). It builds in a
   digest-pinned `ubuntu:24.04` with a SHA-256-pinned Zig and the CEF that
   build.zig pins, and writes the tarball and its `.sha256`. The image stays
   tagged `sketerm-headless-build` as the layer cache for the next release;
   `docker rmi sketerm-headless-build` reclaims it.
3. Tag the commit `v<version>` (`.version` in `build.zig.zon`) and push the
   tag.
4. Publish the GitHub release for that tag with the tarball and the
   `.sha256` attached.
5. Bump `.version` in `build.zig.zon` for the next release.

The binaries' commit stamp is the abbreviated commit id, not the tag: the
build clone fetches no tags, so a bundle built before or after tagging is
stamped alike.
