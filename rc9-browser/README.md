# RC9 isolated browser qualification

The private GitHub branch contains an isolated, data-sanitized RC9 browser bundle. The Skins/Glow application logic and Round Tags modules are from the exact local RC9 working copy, with original and sanitized SHA-256 recorded in `source-manifest.json`. Only embedded historical/player defaults, name aliases, production service host literals, and large raster data URIs are replaced for CI; synthetic fixture data is seeded by `site/w1-preview-adapter.js` after extraction. No club data, production credentials, network writes, migrations to production, deployment, or Cart source is in this branch.

The runner permits only local GET/HEAD app resources, aborts every non-local HTTP(S) request, and the fake Supabase adapter stores local fixture state in the disposable browser context while blocking RPC/function writes. Screenshots and JSON results are emitted to `artifacts/`.
