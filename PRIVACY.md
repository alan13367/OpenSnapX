# OpenSnapX Privacy

OpenSnapX is local-first by design:

- It does not contain analytics, telemetry, advertising, accounts, cloud upload code, or Internet requests.
- Screen contents are read only after macOS grants Screen Recording access and either the user starts a capture or a local MCP client makes a request after the user enables agent access.
- The optional MCP server is disabled by default. It communicates through a local Unix domain socket restricted to the current macOS user, not a TCP network listener, and its enabled/active state is visible in the OpenSnapX menu-bar menu.
- Sandbox exceptions allow file access and Unix socket binding inside `/private/tmp/io.github.alan13367.OpenSnapX/`. They do not grant TCP listening or Internet access.
- While MCP is enabled, any process running as the current macOS user can connect to that socket and request the exposed capture and OCR tools; access is not limited to a particular agent application and requests do not require per-request confirmation.
- MCP access does not require Accessibility permission. OpenSnapX does not focus, unminimize, click, type into, or otherwise control other applications for MCP capture.
- OCR uses Apple's Vision framework on the Mac at the capture's original resolution.
- Smart Redact runs only after the user opens its review. It uses Apple's Vision framework for local text and face detection and, on supported macOS 26 or later systems where Apple Intelligence is already available, may use Apple's on-device Foundation Model to suggest additional sensitive text when that option is enabled in Settings (on by default). It does not use Private Cloud Compute or send the screenshot or recognized text over the Internet.
- Smart Redact suggestions remain in memory unless the user applies them. Applied suggestions become ordinary editable blur, pixelate, or solid-redaction annotations. Enhance Screenshot uses local pixel and color analysis; only an applied crop and backdrop configuration are retained.
- Image captures created through normal OpenSnapX workflows are stored in the app container under Application Support for seven days by default, including captures configured to copy to the clipboard or remain in History without opening the editor. Retention can be changed or disabled in Settings. Turning History off stops saving new captures; existing captures remain until the user explicitly clears History. Editors opened while History is off are memory-only and their captures are released when the editor closes.
- With "Freeze screen while selecting" on (the default), area and text capture take a screenshot of every display when you start the capture, so menus and tooltips stay put while you drag. Those frames are kept in memory only, show the magnifier, and are released as soon as you finish or cancel the selection; only the part you select is kept, according to your settings. Turning the setting off selects on the live screen and captures only after you release.
- Capture Text images are processed in memory for OCR and are never added to history or otherwise retained by OpenSnapX. Recognized text is copied immediately or shown in an editable review window according to the action selected in Settings, then released when that flow ends.
- MCP captures and OCR are processed in memory and are not added to OpenSnapX history. Screenshot bytes are encoded only when the requesting agent explicitly asks for the image and are released after the response.
- A redacted export is flattened, but the original source from a normal capture remains in editable history until that entry is deleted or expires.
- Clipboard writes happen only after the user starts a capture configured to copy its result or presses a copy control. Saving and sharing happen only through an explicit save, drag-and-drop, or system Share sheet action. To give the system Share sheet the selected filename, format, quality, color profile, and DPI, OpenSnapX creates a local temporary export inside its sandbox and deletes it after ten minutes.
- Installing the optional agent skill requires an explicit user action and a macOS file-selection prompt. OpenSnapX does not silently edit agent or MCP client configuration.

If future functionality changes any of these properties, this document and the in-app explanation must change before release.
