# Live release state (specific)

Per-release `release-state.yaml` files use **schema_version `"2"`** (ART path).

## Create

```bash
VERSION=1.19.3
RELEASE=cm-${VERSION}

mkdir -p "releases/${RELEASE}"
cp schema/release-state.template.yaml "releases/${RELEASE}/release-state.yaml"
# Fill: art_group, channels, ocp_versions, versions, phases, etc.
```

Do **not** commit placeholder templates under `releases/`.