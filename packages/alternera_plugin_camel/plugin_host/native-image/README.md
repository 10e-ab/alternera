# This host's native-image metadata

Written by hand, for what this host's own dependencies need that the
runtime jar's recorded metadata (`../host_runtime/record_native_metadata.sh`)
does not cover. `build_native.sh` reads it.

It registers every public constructor and method of the bean types a
written route's `beans:` may create (`written_routes.bean_types`), so
that a step may set any of their properties in the image, not only the
ones a test happened to set. An installation that allows another type
adds it here, with the same two keys, and rebuilds the image.
