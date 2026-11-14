"""Writes native-image metadata for every Camel extension on the classpath.

Camel finds its components, languages, data formats, type converters and
configurers through files under META-INF/services/org/apache/camel/ that
name a class (`class=...`, or one class name per line in
`TypeConverterLoader`), and makes them by reflection. The tracing agent
records only the ones a training run touched, so a route written later that
uses another one (even the `constant` language) fails in the native image.
This registers all of them: every such file as a resource, every class it
names for reflection. Usage: camel_services_metadata.py <out-dir> <jar>...
"""

import json
import os
import sys
import zipfile

PREFIX = "META-INF/services/org/apache/camel/"


def classes_in(jar):
    names = set()
    with zipfile.ZipFile(jar) as archive:
        for entry in archive.namelist():
            if not entry.startswith(PREFIX) or entry.endswith("/"):
                continue
            bare = entry.rsplit("/", 1)[-1] == "TypeConverterLoader"
            for line in archive.read(entry).decode("utf-8", "replace").splitlines():
                line = line.strip()
                if line.startswith("class="):
                    names.add(line[len("class="):].strip())
                elif bare and line and not line.startswith("#"):
                    names.add(line)
    return names


def main(out_dir, jars):
    classes = set()
    for jar in jars:
        classes |= classes_in(jar)

    metadata = {
        "resources": [{"glob": PREFIX + "**"}],
        "reflection": [
            {
                "type": name,
                "allDeclaredConstructors": True,
                "allPublicMethods": True,
                "allDeclaredFields": True,
            }
            for name in sorted(classes)
        ],
    }
    os.makedirs(out_dir, exist_ok=True)
    with open(os.path.join(out_dir, "reachability-metadata.json"), "w") as out:
        json.dump(metadata, out, indent=2)
    print(f"{len(classes)} Camel extension classes registered", file=sys.stderr)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2:])
