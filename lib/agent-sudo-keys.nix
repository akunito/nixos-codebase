# Diego's own keys: who gets sudo by ssh agent (systemSettings.sshAgentSudoKeys, system/security/sudo.nix). Sudo and deploys from these four must never
# ask for a password. Nothing else belongs here: not a key of Aga's, not a service's. desk_a is Diego's own user on DESK_A (2026-12-11).
{
  desk = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4U8/5LIOEY8OtJhIej2dqWvBQeYXIqVQc6/wD/aAon owner@example.com";
  x13 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAwUXqQXLaKW/WjsZ95fjHKU7sIhNEeqW685TbsrePiK owner@example.com";
  w11 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIkhQOHvPAXzA41MYcRBC6Vnv15FDgaFljWVrXoSwk1t akunito@DESK_W11";
  desk_a = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJry3ebbc9eblqUUk/vpoguEtCgapOCO4z98wGuoQSEb akunito@nixosagadesk";
}
