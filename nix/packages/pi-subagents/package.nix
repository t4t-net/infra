{
  buildNpmPackage,
  fetchurl,
  jq,
  lib,
}:
buildNpmPackage rec {
  pname = "pi-subagents";
  version = "0.90.0";

  # published tarball already ships th prebuilt bundle/ + compiled src/, avoiding esbuild/tsc/oxlint
  src = fetchurl {
    url = "https://registry.npmjs.org/pi-subagents/-/pi-subagents-${version}.tgz";
    hash = "sha512-C8fc4uXluFCiE9GhTlepSeYPOCZ44v4DfUMa8KTy7DS/6YKGay+ap96d7BzenlkUlM17dnlLUtbB5DlDJOMJ5Q==";
  };

  # lock only th 6 pure-JS runtime deps; peerDependencies come from pi's runtime at load time
  postPatch = ''
    ${lib.getExe jq} 'del(.devDependencies, .peerDependencies, .peerDependenciesMeta, .scripts)' package.json > package.json.new
    mv package.json.new package.json
    cp ${./package-lock.json} package-lock.json
  '';

  npmDepsHash = "sha256-MKxdE0aEl+0hWSkeafghi6p+NZ+1c35il5nh4Zu2F4M=";
  dontNpmBuild = true;

  meta = {
    description = "Subagent orchestration extension for the pi.dev coding agent";
    homepage = "https://github.com/nicobailon/pi-subagents";
    license = lib.licenses.mit;
  };
}
