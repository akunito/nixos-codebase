{ ... }:
{
  services.keyd = {
    enable = true;
    keyboards.default = {
      ids = [ "*" ];
      settings.main.capslock = "overload(hyper, esc)";
      settings."hyper:C-A-M" = { };
    };
  };
}
