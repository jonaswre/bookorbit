{ bookorbit, module }:
{ pkgs, ... }:
let
  epub = ../server/src/modules/story-guides/test-fixtures/a-study-in-scarlet.epub;
  media = pkgs.runCommand "bookorbit-test-media" { } ''
    mkdir "$out"
    cd ${bookorbit}/lib/bookorbit
    ${pkgs.nodejs_26}/bin/node --input-type=module <<'JS'
    import { PDFDocument } from "pdf-lib";
    import { writeFile } from "node:fs/promises";
    const pdf = await PDFDocument.create();
    pdf.addPage().drawText("BookOrbit");
    await writeFile(process.env.out + "/sample.pdf", await pdf.save());
    JS
    ${pkgs.ffmpeg}/bin/ffmpeg -loglevel error -f lavfi -i sine=duration=2 \
      -f lavfi -i color=blue:size=128x128:duration=1 -map 0:a -map 1:v -frames:v 1 \
      -c:v mjpeg -disposition:v attached_pic -metadata album="Spoken book" "$out/audio.mp3"
  '';
in
{
  name = "bookorbit";

  nodes.machine = {
    imports = [ module ];
    virtualisation.memorySize = 2048;
    services.bookorbit = {
      enable = true;
      database.createLocally = true;
      initialAdmin.email = "admin@example.org";
      libraries = {
        Books = {
          folders = [ "/srv/My Books/ebooks" ];
          organizationMode = "book_per_file";
        };
        Archive = {
          folders = [ "/srv/My Books/archive" ];
          readOnly = true;
          autoScanCronExpression = "0 1 * * *";
        };
      };
      settings = {
        host = "127.0.0.1";
        port = 8080;
        appUrl = "http://127.0.0.1:8080";
        disableLocalAuth = false;
        bulkRunsMaxConcurrent = 2;
      };
    };
    specialisation.expanded.configuration.services.bookorbit.libraries.Comics = {
      folders = [ "/srv/My Books/comics" ];
      allowedFormats = [
        "cbz"
        "cbr"
      ];
    };
    systemd.tmpfiles.settings.bookorbit-test."/srv/My Books/archive".d = {
      user = "bookorbit";
      group = "bookorbit";
      mode = "0750";
    };
  };

  testScript = ''
    import json
    import shlex
    from datetime import timedelta

    url = "http://127.0.0.1:8080"
    api = f"{url}/api/v1"
    curl = "curl --silent --show-error --fail-with-body"
    auth = "-H @/run/bookorbit-test-auth"

    def post(path, body, header=auth):
        payload = shlex.quote(json.dumps(body))
        return json.loads(machine.succeed(f"{curl} {header} --json {payload} {api}/{path}"))

    def save_session(response):
        # The driver prints the commands it runs with succeed(), including headers.
        header = shlex.quote("Authorization: Bearer " + response["accessToken"])
        status, _ = machine.execute(f"echo {header} > /run/bookorbit-test-auth")
        assert status == 0

    with subtest("Migrate the local database and serve the client"):
        machine.wait_for_unit("bookorbit-provision.service")
        machine.succeed(f"{curl} {api}/health")
        machine.succeed(f"{curl} {url}/ | grep BookOrbit")
        machine.succeed("sudo -u bookorbit psql -Atc \"select bookorbit_unaccent('café'), vector_dims('[1,2]'::vector)\" | grep 'cafe|2'")

    with subtest("Sign in to the provisioned account and check the library roots"):
        machine.succeed("sha256sum /var/lib/bookorbit-secrets/* > /run/initial-secrets")
        password = machine.succeed("cat /var/lib/bookorbit-secrets/admin-password").strip()
        login = shlex.quote(json.dumps({"username": "admin", "password": password}))
        status, response = machine.execute(f"{curl} --json {login} {api}/auth/login")
        assert status == 0
        save_session(json.loads(response))
        assert json.loads(response)["user"]["isSuperuser"]
        libraries = json.loads(machine.succeed(f"{curl} {auth} {api}/libraries"))
        assert len(libraries) == 2
        by_name = {item["name"]: item for item in libraries}
        assert by_name["Archive"]["readOnly"]
        assert by_name["Archive"]["autoScanCronExpression"] == "0 1 * * *"
        assert by_name["Books"]["organizationMode"] == "book_per_file"
        config = json.loads(machine.succeed(f"{curl} {auth} {api}/path/config"))
        assert config["root"] == "/srv/My Books"
        machine.succeed("sudo -u bookorbit test -w '/srv/My Books/archive'")
        folder = shlex.quote(json.dumps({"parentPath": "/srv/My Books/archive", "name": "new"}))
        denied = machine.fail(f"{curl} {auth} --json {folder} {api}/path")
        assert "read-only" in denied
        machine.succeed("test ! -e '/srv/My Books/archive/new'")

    with subtest("Upload an EPUB to the writable library"):
        library = by_name["Books"]
        upload = f"{curl} {auth} {api}/libraries/{library['id']}/upload"
        book = json.loads(machine.succeed(f"{upload} -F file=@${epub}"))
        assert book["format"] == "epub"

    with subtest("Convert an EPUB and download the configured KOReader plugin"):
        machine.succeed("sudo -u bookorbit ${bookorbit}/lib/bookorbit/bin/kepubify/kepubify-linux-* --hyphenate --output /tmp/book.kepub.epub ${epub}")
        machine.succeed("test -s /tmp/book.kepub.epub")
        post("koreader/credentials", {"username": "reader", "password": "Reader123"})
        machine.succeed(f"{curl} {auth} {api}/koreader/plugin-package?origin={url} -o /tmp/plugin.zip")
        machine.succeed("${pkgs.unzip}/bin/unzip -t /tmp/plugin.zip bookorbit.koplugin/main.lua")

    with subtest("Extract PDF and audiobook covers inside the systemd sandbox"):
        for filename in ["sample.pdf", "audio.mp3"]:
            result = json.loads(machine.succeed(f"{upload} -F file=@${media}/{filename}"))
            cover = f"{api}/books/{result['bookId']}/cover"
            machine.wait_until_succeeds(f"{curl} {auth} {cover} -o /tmp/cover", timeout=timedelta(minutes=1))
            machine.succeed("test -s /tmp/cover")

    with subtest("Resume after a library was created before progress was saved"):
        progress = "/var/lib/bookorbit-provision/progress.json"
        pending = shlex.quote(json.dumps({"username": "admin", "libraries": ["archive"]}))
        machine.succeed(f"echo {pending} > {progress}")
        machine.succeed("systemctl restart bookorbit-provision.service")
        restored = json.loads(machine.succeed(f"cat {progress}"))
        assert sorted(restored["libraries"]) == ["archive", "books"]

    with subtest("Switch configuration and add one library"):
        machine.succeed("/run/booted-system/specialisation/expanded/bin/switch-to-configuration test >&2")
        machine.wait_for_unit("bookorbit-provision.service")
        declared = json.loads(machine.succeed(f"{curl} {auth} {api}/libraries"))
        assert sorted(item["name"] for item in declared) == ["Archive", "Books", "Comics"]

    with subtest("Restart, sign in and retrieve the original book"):
        credentials = {"username": "admin", "password": "ChangedPassword123"}
        change = shlex.quote(json.dumps({"currentPassword": password, "newPassword": credentials["password"]}))
        status, _ = machine.execute(f"{curl} {auth} --json {change} {api}/auth/change-password")
        assert status == 0
        machine.succeed("systemctl restart bookorbit.service")
        machine.wait_for_unit("bookorbit-provision.service")
        machine.succeed("sha256sum --check /run/initial-secrets")
        save_session(post("auth/login", credentials, ""))
        libraries = json.loads(machine.succeed(f"{curl} {auth} {api}/libraries"))
        assert len(libraries) == 3
        saved = json.loads(machine.succeed(f"{curl} {auth} {api}/books/{book['bookId']}"))
        assert saved["libraryId"] == library["id"]
        assert saved["id"] == book["bookId"]
  '';
}
