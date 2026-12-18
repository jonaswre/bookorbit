{ module }:
{ pkgs, ... }:
{
  name = "bookorbit-external-database";

  nodes.machine = { config, lib, ... }: {
    imports = [ module ];
    virtualisation.memorySize = 2048;

    # Provision PostgreSQL separately and require password authentication over TCP.
    services.postgresql = {
      enable = true;
      settings.port = 5544;
      extensions = ps: [ ps.pgvector ];
      ensureDatabases = [ "library" ];
      ensureUsers = [ { name = "books@cluster"; } ];
      authentication = lib.mkBefore "host library all 127.0.0.1/32 scram-sha-256";
    };
    systemd.services.postgresql-setup.serviceConfig.ExecStartPost =
      let
        init = pkgs.writeText "bookorbit-test.sql" ''
          CREATE EXTENSION IF NOT EXISTS vector;
          ALTER DATABASE library OWNER TO "books@cluster";
          ALTER ROLE "books@cluster" PASSWORD 'test@password';
        '';
      in
      [ "${config.services.postgresql.package}/bin/psql -v ON_ERROR_STOP=1 -d library -f ${init}" ];

    services.bookorbit = {
      enable = true;
      environmentFile = "/etc/bookorbit-test.env";
      jwtSecretFile = "/etc/bookorbit-test.jwt";
      database = {
        passwordFile = "/etc/bookorbit-test.pg";
        host = "127.0.0.1";
        port = 5544;
        name = "library";
        user = "books@cluster";
        sslMode = "disable";
      };
      settings = {
        dataDir = "/srv/Orbit Data";
        bookDockPath = "/srv/Book Dock";
        host = "127.0.0.1";
        trustProxy = false;
        logLevel = "warn";
      };
    };
    environment.etc = {
      "bookorbit-test.env".text = "SETUP_BOOTSTRAP_TOKEN=bootstrap-test\n";
      "bookorbit-test.jwt".text = "isolated-database-test\n";
      "bookorbit-test.pg".text = "test@password\n";
      "bookorbit-test.admin".text = "AnotherPassword123\n";
    };
    specialisation.adopt.configuration.services.bookorbit = {
      initialAdmin = {
        email = "other@example.org";
        passwordFile = "/etc/bookorbit-test.admin";
      };
      libraries.Extra.folders = [ "/srv/extra" ];
    };
  };

  testScript = ''
    import json
    import shlex

    machine.wait_for_unit("bookorbit.service")
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:3000/api/v1/health")
    machine.succeed("curl -fsS http://127.0.0.1:3000/api/v1/auth/setup-status | grep '\"needsSetup\":true'")
    machine.succeed("sudo -u bookorbit test -w '/srv/Orbit Data'")
    machine.succeed("sudo -u bookorbit test -w '/srv/Book Dock'")
    machine.succeed("sudo -u postgres psql -p 5544 -d library -Atc 'SELECT count(*) FROM drizzle.__drizzle_migrations' | grep -E '^[1-9][0-9]+'")
    machine.fail("sudo -u postgres psql -p 5544 -d bookorbit -Atc 'SELECT 1'")

    with subtest("Keep an existing installation when provisioning is enabled later"):
        api = "http://127.0.0.1:3000/api/v1"
        credentials = {"username": "original", "password": "ManualPassword123"}
        account = shlex.quote(json.dumps(dict(credentials, name="Original", email="original@example.org")))
        machine.succeed(f"curl -fsS --json {account} -H 'x-setup-token: bootstrap-test' {api}/auth/setup -o /dev/null")
        machine.succeed("/run/booted-system/specialisation/adopt/bin/switch-to-configuration test >&2")
        machine.wait_for_unit("bookorbit-provision.service")
        login = shlex.quote(json.dumps(credentials))
        machine.succeed(f"curl -fsS --json {login} {api}/auth/login -o /dev/null")
        count = machine.succeed("sudo -u postgres psql -p 5544 -d library -Atc 'SELECT count(*) FROM libraries'")
        assert int(count) == 0
  '';
}
