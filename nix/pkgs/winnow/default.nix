{
  lib,
  python3,
  qt6,
}:

python3.pkgs.buildPythonApplication rec {
  pname = "winnow";
  version = "20260715";
  pyproject = true;

  src = ./.;

  build-system = [ python3.pkgs.hatchling ];

  dependencies = [
    python3.pkgs.pyside6
    python3.pkgs.pillow
    python3.pkgs.send2trash
  ];

  # PySide6 needs its Qt platform plugin (xcb on Linux, cocoa on darwin) on
  # QT_PLUGIN_PATH at runtime; wrapQtAppsHook wraps $out/bin/winnow with that
  # automatically on both platforms. It needs qtbase in buildInputs to find
  # the plugin prefix to wrap with.
  nativeBuildInputs = [ qt6.wrapQtAppsHook ];
  buildInputs = [ qt6.qtbase ];

  nativeCheckInputs = [
    python3.pkgs.pytestCheckHook
    python3.pkgs.pytest-qt
  ];
  # tests/test_ui moves files to the Trash and follows real file arrivals,
  # which fail inside the darwin build sandbox, and one of them hangs.
  enabledTestPaths = [ "tests/test_core" ];
  # QFileSystemWatcher listens through FSEvents on darwin, and no event
  # reaches a build inside the nix sandbox.
  disabledTests = lib.optionals python3.stdenv.hostPlatform.isDarwin [
    "test_file_event_reports_an_arrival"
  ];

  meta = {
    description = "Fast photo viewer for culling JPEG photos";
    mainProgram = "winnow";
    license = lib.licenses.mit;
    platforms = lib.platforms.unix;
  };
}
