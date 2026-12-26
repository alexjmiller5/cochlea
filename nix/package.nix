{ lib, stdenvNoCC, fetchurl, unzip
, version ? "0.10.6"
, url ? "https://github.com/alexjmiller5/cochlea/releases/download/v${version}/Cochlea-v${version}.zip"
, hash ? "sha256-K98G/penu8dpvMfEL6SGMVV8ljFSOogRUtVc09hAiV8="
}:
stdenvNoCC.mkDerivation {
  pname = "cochlea";
  inherit version;
  src = fetchurl { inherit url hash; };
  nativeBuildInputs = [ unzip ];
  phases = [ "unpackPhase" "installPhase" ];
  unpackPhase = ''unzip -q "$src"'';
  # The release is already signed and notarized. Even shebang rewriting or
  # stripping an embedded executable would invalidate its sealed contents.
  dontFixup = true;
  dontStrip = true;
  installPhase = ''
    mkdir -p "$out/Applications"
    cp -R Cochlea.app "$out/Applications/"
  '';
  meta = {
    description = "Offline music recognition for macOS";
    homepage = "https://github.com/alexjmiller5/cochlea";
    platforms = lib.platforms.darwin;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
