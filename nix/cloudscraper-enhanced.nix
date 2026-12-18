{
  lib,
  buildPythonPackage,
  fetchPypi,
  setuptools,
  wheel,
  requests,
  requests-toolbelt,
  pyparsing,
  pyopenssl,
  pycryptodome,
  websocket-client,
  brotli,
  certifi,
}:

buildPythonPackage (finalAttrs: {
  pname = "cloudscraper-enhanced";
  version = "3.0.0";
  pyproject = true;

  src = fetchPypi {
    pname = "cloudscraper_enhanced";
    inherit (finalAttrs) version;
    hash = "sha256-gIIkGHawBNaDRaeRG1lMh6asGjH9sTYGEx57HAjqZBg=";
  };

  build-system = [
    setuptools
    wheel
  ];
  # BookOrbit explicitly uses the native interpreter. js2py requires an older Python.
  pythonRemoveDeps = [ "js2py" ];
  dependencies = [
    requests
    requests-toolbelt
    pyparsing
    pyopenssl
    pycryptodome
    websocket-client
    brotli
    certifi
  ];
  pythonImportsCheck = [ "cloudscraper" ];

  meta = {
    description = "Python HTTP client used by the Kobo metadata provider";
    homepage = "https://pypi.org/project/cloudscraper-enhanced/";
    license = lib.licenses.mit;
  };
})
