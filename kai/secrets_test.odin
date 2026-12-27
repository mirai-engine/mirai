package kai

import "core:testing"

@(test)
secret_paths_allow_only_env_templates :: proc(t:^testing.T) {
    secrets:=Ignore{rules=make([dynamic]Ignore_Rule,context.temp_allocator)}
    _,why:=ignore_parse(&secrets,SECRET_PATTERNS)
    testing.expect_value(t,why,"")
    testing.expect_value(t,len(secrets.rules),15)
    for path in ([]string{".env.example",".env.sample",".env.template",".env.dist","deploy/.ENV.Example","docs/notes"}) {
        testing.expect(t,!secret_path(&secrets,path),path)
    }
    for path in ([]string{".env",".env.local",".env.production",".env.secret","deploy/credentials.json",
                          "deploy/.ENV.LOCAL","cert.pem","private.key",".env.sample.bak",".env.secret/.env.example"}) {
        testing.expect(t,secret_path(&secrets,path),path)
    }
}
