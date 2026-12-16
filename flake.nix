{
  description = "bidama-sodan, a blue distribution";

  inputs.blue.url = "github:pleme-io/blue";
  inputs.forge-gen.url = "github:pleme-io/forge-gen/2a6b7baf34bdb24afd23642f7678c7a8b5a7656c";

  outputs = { blue, forge-gen, ... }:
    let
      project = blue.lib.project { src = ./.; };
      contractFresh = system:
        let
          pkgs = blue.inputs.nixpkgs.legacyPackages.${system};
          src = pkgs.lib.fileset.toSource {
            root = ./.;
            fileset = pkgs.lib.fileset.unions [
              ./forge-gen.toml
              ./spec/model-socket.schema.yaml
              ./bidamas/sodan/contract/contract.b
            ];
          };
        in
        pkgs.runCommand "contract-types-fresh" { } ''
          cd ${src}
          ${forge-gen.packages.${system}.default}/bin/forge-gen render --manifest forge-gen.toml --check
          touch $out
        '';
    in
    project // {
      checks = builtins.mapAttrs
        (system: checks: checks // { contract-types-fresh = contractFresh system; })
        project.checks;
    };
}
