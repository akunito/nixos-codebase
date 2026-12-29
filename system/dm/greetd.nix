{ config, lib, pkgs, systemSettings, ... }:

let
  greetdEnabled = systemSettings.greetdEnable or false;
in
{
  security.pam.services = lib.mkIf greetdEnabled {
    login.enableKwallet = true;
    greetd.enableKwallet = true;
  };

  services.greetd = lib.mkIf greetdEnabled {
    enable = true;
  };

  services.displayManager.regreet = lib.mkIf greetdEnabled {
    enable = true;
    settings = {
      background = {
        path = "${systemSettings.background-package}";
        fit = "Cover";
      };
      appearance = {
        greeting_msg = "Welcome back!";
      };
    };
  };

  environment.etc."greetd/regreet.css" = lib.mkIf greetdEnabled {
    text = ''
      window {
        background: rgba(30, 30, 46, 0.95);
      }

      button {
        border-radius: 8px;
        padding: 8px 16px;
        transition: all 200ms ease;
      }

      button:hover {
        background: rgba(137, 180, 250, 0.2);
      }

      entry {
        border-radius: 8px;
        padding: 8px;
        border: 1px solid rgba(137, 180, 250, 0.3);
      }

      entry:focus {
        border-color: rgba(137, 180, 250, 0.8);
      }
    '';
  };
}
