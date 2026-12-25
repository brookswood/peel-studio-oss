# Peel Studio — Brand & App-Icon SVG Assets

Standalone vector brand assets for **Peel Studio** (Web & iOS), implementing `/workspace/inputs/brand-guide.md`.

## Asset Inventory

| File | Purpose | ViewBox | Background |
| :--- | :--- | :--- | :--- |
| `peel-studio-mark.svg` | Standalone geometric peeled-layer mark | `0 0 128 128` | Transparent |
| `peel-studio-app-icon.svg` | iOS Home Screen & Web app icon (~18% safe-area padding) | `0 0 1024 1024` | Primary Ink (`#111827`, full-bleed) |
| `peel-studio-wordmark-light.svg` | Horizontal mark + wordmark for light surfaces | `0 0 460 128` | Transparent |
| `peel-studio-wordmark-dark.svg` | Horizontal mark + wordmark for dark surfaces | `0 0 460 128` | Transparent |
| `peel-studio-mark-mono-dark.svg` | Monochrome mark for light surfaces & print | `0 0 128 128` | Transparent |
| `peel-studio-mark-mono-light.svg` | Monochrome mark for dark surfaces | `0 0 128 128` | Transparent |

## Color Tokens

| Token | Hex | Role |
| :--- | :--- | :--- |
| Studio Backdrop | `#F6F7F9` | Outer workspace backdrop |
| Studio Surface | `#FFFFFF` | Cards, tool rails, inspector panels, artboard |
| Primary Ink | `#111827` | Headings, primary labels, text on Peel Gold |
| Muted Slate | `#6B7280` | Secondary labels, helper text, inactive icons |
| Peel Gold (Primary Accent) | `#F5B800` | Primary CTAs, AI Generate / Peel actions, front peeled card |
| Studio Indigo (Interactive Accent) | `#4F46E5` | Selection bounding boxes, active tool state, back card |
| Success | `#10B981` | Exported / saved confirmations |
| Destructive / Quota | `#EF4444` | Delete actions, error banners, quota-reached warnings |

## Typography

- **Wordmark & Headings:** `Plus Jakarta Sans` (fallback: `Outfit`, `system-ui`, `-apple-system`, `sans-serif`), Bold (`700`), `-0.02em` tracking.
- **UI Controls & Inspectors:** `Inter`.

## Clear-Space & Minimum Size Rules

- **Clear Space:** Maintain a minimum clear-space margin around `peel-studio-mark.svg` and `peel-studio-wordmark-*.svg` equal to **25% of the mark's width** (32 units on the 128-unit grid).
- **Minimum Sizes:**
  - Standalone mark: `16px × 16px` (favicon), `24px × 24px` (in-app header).
  - Horizontal wordmark: `120px` wide minimum.
- **App Icon Safe Area:** `peel-studio-app-icon.svg` places the mark inside `[179.2 .. 844.8]` on a `1024 × 1024` full-bleed `#111827` square (~17.5% padding per side), keeping all geometry safely inside iOS squircle masks and Web maskable icon safe zones with zero alpha-channel corners.

## WCAG 2.1 AA Contrast Verification

All primary pairings used across the brand assets and UI tokens exceed WCAG 2.1 AA (`4.5:1` normal text, `3:1` large text / non-text graphics):

| Foreground | Background | Contrast Ratio | WCAG 2.1 Level |
| :--- | :--- | :--- | :--- |
| `#111827` (Primary Ink) | `#F5B800` (Peel Gold) | `9.92:1` | AAA (Text & Graphics) |
| `#111827` (Primary Ink) | `#FFFFFF` (Studio Surface) | `17.74:1` | AAA (Text & Graphics) |
| `#111827` (Primary Ink) | `#F6F7F9` (Studio Backdrop) | `16.55:1` | AAA (Text & Graphics) |
| `#FFFFFF` (Studio Surface) | `#111827` (Primary Ink) | `17.74:1` | AAA (Text & Graphics) |
| `#FFFFFF` (Studio Surface) | `#4F46E5` (Studio Indigo) | `6.29:1` | AA+ (Text & Graphics) |
| `#4F46E5` (Studio Indigo) | `#FFFFFF` (Studio Surface) | `6.29:1` | AA+ (Text & Graphics) |

> **Usage Note:** Never place `#F5B800` text or unoutlined `#F5B800` icons directly on `#FFFFFF` (`1.79:1` contrast). Always pair Peel Gold with `#111827` ink or `#111827` strokes.
