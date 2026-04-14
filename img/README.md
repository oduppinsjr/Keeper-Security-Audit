# Logo Files

Drop brand logo files here and reference them in `.env`.

## Naming convention (suggested)

| File                    | Used for                     |
|-------------------------|------------------------------|
| `worldvia-logo.png`     | `@worldvia.com` users        |
| `safeharbors-logo.png`  | `@safeharbors.com` users     |

## Requirements

- **Formats supported:** PNG, JPG/JPEG, GIF, SVG
- **Recommended dimensions:** 200 × 48 px (or any aspect ratio — the email
  template constrains to `max-width: 200px` / `max-height: 48px` automatically)
- **File size:** Keep under ~100 KB. Logos are embedded as inline base64 in
  every email, so smaller = faster delivery.

## How it works

The script reads the file, converts it to a base64 data URI, and injects it
directly into the `<img>` tag. This means:

- No external image hosting required
- Works in Outlook, Apple Mail, and web browsers
- The image renders even when "Download images" is blocked in Outlook,
  because the image data is part of the email body itself

## .gitignore note

Logo PNG/JPG files in this folder **are safe to commit** — they contain no
secrets. Only `.env` and the data snapshot (`security-data.json`) are gitignored.
