# Straightener

A native macOS app for straightening photos of buildings: put the four corners of the grid on a facade, and the photo is perspective-corrected so its verticals and horizontals are truly straight.

Built with Swift, SwiftUI and AppKit for Apple Silicon. A small Metal kernel runs inside Core Image and does the warping on the GPU.

## Build and run

Open `Straightener.xcodeproj` in Xcode and press Run, or from the terminal:

```bash
./scripts/build.sh            # builds build/Straightener.app
./scripts/build.sh --install  # and copies it to /Applications
```

Requires Xcode 26 or later and macOS 15 or later.

## Using it

- **Open a photo**: drag it in from Finder, Photos or a web browser (including Google Images), paste it with ⌘V, use File ▸ Open (⌘O), or drop it on the Dock icon. Every format macOS can read works, including AVIF, HEIC, WebP, JPEG XL and camera RAW.
- **Place the grid**: drag the corner handles onto the corners of the facade. The handles stay the same size at any zoom level. While you drag, a loupe shows the corner magnified, along with the two grid edges that meet there. Hold ⇧ to move a corner only horizontally or vertically.
- **Fine-tune**: click a handle, then use the arrow keys to nudge it 1 px (⇧ for 10 px, ⌥ for ¼ px). Tab cycles through the corners.
- **Check straightness**: a linked crosshair follows the pointer (⌘' toggles it). Over the preview, it is straight there and appears warped onto the grid in the editor, following the perspective. Over the editor, it appears only while the pointer is inside the grid, and it is mirrored straight in the preview. *Extend Edges* continues the grid's sides across the photo so you can line them up with long building edges.
- **Navigate**: pinch or ⌘-scroll to zoom, scroll with two fingers to pan, or drag any empty area. A mouse wheel zooms. ⌘0 fits the photo to the window, ⌘1 shows it at actual size, and double-clicking toggles between the two.
- **Result**: the inspector on the right shows the straightened preview. *Proportions ▸ Automatic* recovers the facade's real width-to-height ratio from the perspective, using the lens focal length from the photo's EXIF data when it is there. *Custom* lets you type known dimensions, such as 12 × 8 m. *Area* switches between cropping to the grid and keeping the entire photo.
- **Output**: Export (⌘E) saves JPEG, HEIC, AVIF, PNG or TIFF at full resolution, keeping the colour profile and metadata. Copy (⇧⌘C) puts the result on the clipboard. You can also drag the preview straight into Finder or another app. Rotate Left/Right (⌘L / ⌘R) turns the result in 90° steps.

## Project layout

| Folder | Contents |
| --- | --- |
| `Straightener/Engine` | Homography maths, aspect-ratio estimation, the Metal warp kernel, image decoding |
| `Straightener/Import` | Paste and drag-and-drop handling: files, image data, file promises, web links |
| `Straightener/Editor` | The editor canvas: zoom, pan, handles, guides, loupe |
| `Straightener/Inspector` | Preview pane and settings |
| `Straightener/Export` | Export formats, clipboard and drag-out |
| `Straightener/App` | App entry point, menus, window layout, shared state |

The original web version of this tool (React and OpenCV.js) is still in `src/`.
