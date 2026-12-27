import Foundation

/// What scripts get: a `stardive` command on PATH and a `stardive` Python module, both calling `Stardive act`.
public enum ActKit {
    public static var binDirectory: URL { StardiveLog.directory.appending(path: "bin") }
    public static var pythonDirectory: URL { StardiveLog.directory.appending(path: "python") }
    public static var scratch: URL { SessionFactory.workingDirectory.appending(path: "act") }

    /// Writes the `stardive` wrapper (pointing at `binary`), the Python module and its old-name alias `dive` under `root`.
    public static func install(binary: String, root: URL = StardiveLog.directory) throws {
        let fm = FileManager.default
        let (bin, python) = (root.appending(path: "bin"), root.appending(path: "python"))
        for dir in [bin, python, root.appending(path: "scratch/act")] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        let wrapper = bin.appending(path: "stardive")
        try "#!/bin/sh\nexec '\(binary.replacingOccurrences(of: "'", with: "'\\''"))' \"$@\"\n".write(to: wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        try Self.python.write(to: python.appending(path: "stardive.py"), atomically: true, encoding: .utf8)
        try "# The app's old name; scripts should import stardive.\nfrom stardive import *\n".write(to: python.appending(path: "dive.py"), atomically: true, encoding: .utf8)
    }

    /// Environment for claude, inherited by its Bash tool and the scripts it runs.
    public static func environment(owner: Int32, fake: String?, actionLog: String?, overlay: String) -> [String: String] {
        var env = ["STARDIVE_OWNER": String(owner), "STARDIVE_OVERLAY": overlay, "STARDIVE_BIN": binDirectory.appending(path: "stardive").path,
                   "PYTHONPATH": pythonDirectory.path]
        if let fake {
            env["STARDIVE_FAKE"] = fake
            env["STARDIVE_FAKE_STATE"] = scratch.appending(path: "fake-frame").path
        }
        if let actionLog { env["STARDIVE_ACTIONS"] = actionLog }
        return env
    }

    /// Bare words after the tool name, in order, for `stardive act click 100 200`.
    public static let positional: [String: [String]] = [
        "click": ["x", "y"], "pixel": ["x", "y"], "type": ["text"], "key": ["combo"], "scroll": ["x", "y", "direction"],
        "drag": ["from_x", "from_y", "to_x", "to_y"], "open_app": ["name"], "open_url": ["url"], "wait": ["ms"],
        "find_text": ["text"], "say": ["text"],
    ]

    /// `stardive act TOOL '{"x": 1}'` or `stardive act TOOL 1 2`.
    public static func arguments(_ tool: String, _ words: [String]) throws -> [String: JSONValue] {
        if words.count == 1, words[0].hasPrefix("{") {
            guard case .object(let object)? = try? JSONDecoder().decode(JSONValue.self, from: Data(words[0].utf8)) else {
                throw DesktopError("arguments must be a JSON object")
            }
            return object
        }
        let names = positional[tool] ?? []
        guard words.count <= names.count else { throw DesktopError("\(tool) takes \(names.joined(separator: " "))") }
        var args: [String: JSONValue] = [:]
        for (name, word) in zip(names, words) { args[name] = Double(word).map(JSONValue.number) ?? .string(word) }
        return args
    }

    static let python = #"""
    """Stardive's screen tools for scripts: stardive.click(x, y), stardive.pixel(x, y), stardive.find_text("Send"), ...
    Coordinates are pixels in Stardive's screenshots. Each call runs `stardive act` and raises on failure."""
    import json, os, subprocess

    _STARDIVE = os.environ.get("STARDIVE_BIN") or os.path.expanduser("~/.local/share/stardive/bin/stardive")

    def act(tool, **args):
        out = subprocess.run([_STARDIVE, "act", tool, json.dumps(args)], capture_output=True, text=True)
        data = json.loads(out.stdout or "{}")
        if not data.get("ok"):
            raise RuntimeError(data.get("error") or out.stderr.strip() or "stardive act failed")
        return data

    def screenshot(): return act("screenshot")
    def click(x, y, button="left", count=1, foreground=False, screenshot=True): return act("click", x=x, y=y, button=button, count=count, foreground=foreground, screenshot=screenshot)
    def type(text, foreground=False, screenshot=True): return act("type", text=text, foreground=foreground, screenshot=screenshot)
    def key(combo, foreground=False, screenshot=True): return act("key", combo=combo, foreground=foreground, screenshot=screenshot)
    def scroll(x, y, direction, pixels=400, foreground=False, screenshot=True): return act("scroll", x=x, y=y, direction=direction, pixels=pixels, foreground=foreground, screenshot=screenshot)
    def drag(from_x, from_y, to_x, to_y, screenshot=True): return act("drag", from_x=from_x, from_y=from_y, to_x=to_x, to_y=to_y, screenshot=screenshot)
    def open_app(name): return act("open_app", name=name)
    def open_url(url): return act("open_url", url=url)
    def wait(ms=500, fixed=False): return act("wait", ms=ms, fixed=fixed)
    def say(text, **style): return act("say", text=text, **style)
    def draw_shape(kind, x, y, **more): return act("draw_shape", kind=kind, x=x, y=y, **more)
    def draw_text(text, x, y, **more): return act("draw_text", text=text, x=x, y=y, **more)
    def clear_drawings(screenshot=True): return act("clear_drawings", screenshot=screenshot)
    def pixel(x, y): return tuple(act("pixel", x=x, y=y)["rgb"])
    def find_text(text): return act("find_text", text=text)["boxes"]
    """#
}
