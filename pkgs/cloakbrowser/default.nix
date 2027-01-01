# CloakBrowser: prebuilt Chromium with 58 source-level stealth patches
# (https://github.com/CloakHQ/CloakBrowser). v146 line is the free build
# (free for personal/commercial use, no redistribution); v148+ is Pro-keyed.
# NixOS builds a real binary: the tarball ships only chrome + resources and
# relies on the host's system libs, so autoPatchelfHook bakes a store RPATH
# from the standard Chromium dep set instead of a runtime LD_LIBRARY_PATH shim.
{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  makeWrapper,
  alsa-lib,
  atk,
  at-spi2-atk,
  at-spi2-core,
  cairo,
  cups,
  dbus,
  expat,
  fontconfig,
  freetype,
  glib,
  libdrm,
  libuuid,
  libxkbcommon,
  libxext,
  libxfixes,
  libxrandr,
  mesa,
  nspr,
  nss,
  pango,
  udev,
  xorg,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "cloakbrowser";
  version = "146.0.7680.177.5";

  src = fetchurl {
    url = "https://github.com/CloakHQ/CloakBrowser/releases/download/chromium-v${finalAttrs.version}/cloakbrowser-linux-x64.tar.gz";
    hash = "sha256-ShK83pX6G7G+7ytBq15cJ8Nr544749DayMZNcFIWZw4=";
  };

  nativeBuildInputs = [
    autoPatchelfHook
    makeWrapper
  ];

  buildInputs = [
    alsa-lib
    atk
    at-spi2-atk
    at-spi2-core
    cairo
    cups
    dbus
    expat
    fontconfig
    freetype
    glib
    libdrm
    libuuid
    libxkbcommon
    mesa # libgbm
    nspr
    nss
    pango
    udev
    xorg.libX11
    xorg.libxcb
    xorg.libXcomposite
    xorg.libXdamage
    libxext
    libxfixes
    libxrandr
  ];

  unpackPhase = ''
    tar xzf $src
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/libexec/cloakbrowser $out/bin
    cp -a . $out/libexec/cloakbrowser
    # Chromium resolves its resources (.pak, icudtl.dat) relative to the
    # real binary location; the wrapper only adds PATH convenience.
    makeWrapper $out/libexec/cloakbrowser/chrome $out/bin/chrome
    makeWrapper $out/libexec/cloakbrowser/chrome $out/bin/cloakbrowser
    runHook postInstall
  '';

  meta = {
    description = "Stealth Chromium build with source-level fingerprint patches";
    homepage = "https://github.com/CloakHQ/CloakBrowser";
    license = lib.licenses.unfreeRedistributableIndividualUse;
    platforms = [ "x86_64-linux" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
})
