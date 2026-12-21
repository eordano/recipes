{
  keysDir,

  secretsRoot,

  yubikeyIdentities ? [ ],

  backupIdentity ? null,

  recoveryPubkeys ? [ ],

  nullHostPubkey ? null,

  perHostSubdir ? "/secrets/per-host",

  generatedSecretsDir ? (secretsRoot + "/secrets/generated"),
}:
let
  key =
    file:
    "${builtins.path {
      path = keysDir + "/${file}";
      name = file;
    }}";
in
name: pubkey: {
  age.rekey =
    (
      if pubkey != null then
        {
          hostPubkey = pubkey;
        }
      else if nullHostPubkey != null then
        {
          hostPubkey = nullHostPubkey;
        }
      else
        { }
    )
    // {
      storageMode = "local";
      localStorageDir = secretsRoot + (perHostSubdir + "/${name}");
      inherit generatedSecretsDir;

      masterIdentities =
        (map key yubikeyIdentities)
        ++ (
          if backupIdentity == null then
            [ ]
          else
            [
              {
                identity = key backupIdentity.identity;
                inherit (backupIdentity) pubkey;
              }
            ]
        );

      extraEncryptionPubkeys = map (f: keysDir + "/${f}") recoveryPubkeys;
    };
}
