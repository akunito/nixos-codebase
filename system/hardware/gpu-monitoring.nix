{ pkgs, systemSettings, lib, ... }:

{
  environment.systemPackages = with pkgs; lib.mkMerge [
    
    (lib.mkIf (systemSettings.gpuType == "amd") [
      btop-rocm
      
      rocmPackages.rocm-smi
      
      nvtopPackages.amd
      
      radeontop
    ])

    (lib.mkIf (systemSettings.gpuType == "intel") [
      btop
      
      nvtopPackages.intel
      
      intel-gpu-tools
    ])
    
    (lib.mkIf (systemSettings.gpuType == "nvidia") [
      btop
      nvtopPackages.nvidia
    ])

    (lib.mkIf (!(lib.elem systemSettings.gpuType [ "amd" "intel" "nvidia" ])) [
      btop
    ])
  ];
  
}

