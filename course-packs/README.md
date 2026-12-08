# Native Atelier course packs (v1)

Use the [Draft 2020-12 JSON Schema](course-pack-v1.schema.json) to validate a text-only pack for the iPhone, iPad, and Mac app. Save the original UTF-8 `.json` file locally, then use **Library → Browse Courses → Import from Files**. Check the preview and choose **Install pack**. Previewing a pack doesn't install it or switch paths. To start using an installed path, open it under Learning paths and choose the next study day or, if your first day is untouched, start today.

| Pack | Contents | File |
|---|---|---|
| A1 Extended v1 | One eight-lesson path: four original bundled A1 lessons followed by four new lessons. | [atelier-a1-extended.json](../App/Core/Resources/course-packs/atelier-a1-extended.json) |
| A2/B1 Extended v1 | Eight new lessons across extended A2, B1, bridge, and travel paths. Uses the legacy bundled course; A1 Extended isn't required. | [atelier-a2-b1-extended.json](../App/Core/Resources/course-packs/atelier-a2-b1-extended.json) |

These are original Atelier Français lessons created with AI assistance, not textbook excerpts or certification material. The JSON files are the canonical pack sources. Contribute your own text or material you have permission to redistribute, retain accurate `author` credit, and include English and Simplified Chinese explanations and translations. Do not copy restricted textbook material or embed media. The app supplies pronunciation separately.

## GitHub discovery

The app reads [`course-pack-discovery.json`](../course-pack-discovery.json) from the repository root. Its v1 `directory` is a relative folder of one to eight segments. Each segment is 1–48 ASCII letters, digits, hyphens, or underscores and starts and ends with a letter or digit. The app scans that folder directly, not a second membership list. Name a pack file with a valid pack-style basename and `.json`, and check in regular files rather than symlinks. To relocate downloads, commit the new path and folder contents together on `main`; configuration, listing, and selected file stay on that one commit. Moving a file used by the app's offline bundled-course loader is a separate change: the discovery setting only controls GitHub browsing.

The app's fallback pins point to known file paths at older immutable commits, so moving the discovery folder doesn't invalidate them. They are not the list of discoverable packs and don't grant sync eligibility.

## What validation covers

- **The schema** checks the native `atelier-francais/course-pack` header, version `1`, positive revision, pack and lesson ID shape, reserved pack IDs (`original`, `b1-starter`, and `companion`), field types, and limits: 1–60 lessons, 1–60 words per lesson, 1–12 paths, and 1–120 lesson references per path. Leave `media` absent, null, or empty. The importer ignores unknown fields; their presence doesn't enable features.
- **The app** additionally checks the 2,000,000-byte file limit; duplicate pack, lesson, path, and per-lesson word IDs; and references to existing lessons and bundled verbs. Use a lesson's short ID for a lesson in the same pack and `pack-id/lesson-id` for a lesson already available in the app, such as `original/a1-01`. Path references are checked against the local library. Use stable IDs, keep paragraphs and translations meaningful, and use known IDs from the [bundled course](../App/Core/Resources/course.json) for verb and grammar references. Schema validation alone does not establish that the app can install a pack.

Manual imports are local, with no upload. V1 doesn't support replacing an installed pack with the same ID, ZIP/audio packs, signed official packs, or syncing imported material. Publishing a JSON file here doesn't automatically add it to an installed app.
