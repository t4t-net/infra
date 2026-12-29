{ ... }:
{
  "golden-experience" = {
    system = "x86_64-linux";
    stateVersion = "25.11";
    sshPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMr/j1AJxcbzhfsN2iZ7cQnVzmBsJH6FcJxvT8eEUoEL";
    deployment = {
      targetHost = "golden-experience.tail09d5b.ts.net";
      targetPort = 22;
      targetUser = "root";
    };
  };
  "experimental-skin" = {
    system = "x86_64-linux";
    stateVersion = "26.05";
    machineID = "e9176ca3f729792c10ef27ed6a4ad2e2";
    sshPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPL5V0jwonNuoI/xs4L35zWLRRTAND7A1e1WZu99V+kp";
    deployment = {
      targetHost = "experimental-skin.tail09d5b.ts.net";
      targetPort = 22;
      targetUser = "root";
    };
  };
  "ghostholding" = {
    system = "x86_64-linux";
    stateVersion = "25.11";
    machineID = "897f39ed1483490a86add609cc4570bb";
    sshPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAJOdJCK9bK++zCrAqJ5qkvakYMZbcWKynbaWo4F30Jk";
    deployment = {
      targetHost = "ghostholding.tail09d5b.ts.net";
      targetPort = 22;
      targetUser = "root";
    };
  };
  "peer2peer" = {
    system = "x86_64-linux";
    stateVersion = "26.05";
    machineID = "b355711b63fb4686aad0e0412556e6c4";
    sshPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPz54HjkBeZLYPQMrIaKxl5UmIPcNbHh8L3kNmIgiVRx";
    deployment = {
      targetHost = "peer2peer.tail09d5b.ts.net";
      targetPort = 22;
      targetUser = "root";
      tags = [ "auto-deploy" ];
    };
    build = {
      maxJobs = 24;
      sshUser = "nix";
      speedFactor = 10;
      supportedFeatures = [
        "kvm"
        "benchmark"
        "big-parallel"
      ];
    };
  };
  "pawpatch" = {
    system = "x86_64-linux";
    stateVersion = "26.05";
    machineID = "0032bea4f490416188be462cf964e544";
    sshPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPBFwz8SD8+Yg6BYpd1geNVUsTrFSpm9tVX1dpQtDrw9";
    deployment = {
      targetHost = "pawpatch.tail09d5b.ts.net";
      targetPort = 22;
      targetUser = "root";
      tags = [ "auto-deploy" ];
    };
  };
  "psychoboost" = {
    system = "x86_64-linux";
    stateVersion = "26.05";
    machineID = "38c3607e2f1d4fd5ad52424acd68cdff";
    sshPublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOQP5dUoKULsDpiI73oZabny2hb0Cxw37Qfnnh7pM8QU";
    deployment = {
      targetHost = "psychoboost.tail09d5b.ts.net";
      targetPort = 22;
      targetUser = "root";
      tags = [ "auto-deploy" ];
    };
    build = {
      # 62G of ram, so 64 jobs is <1G each and one llvm build away from the oom killer. the
      # threads run out way after the memory does
      maxJobs = 32;
      sshUser = "nix";
      speedFactor = 10;
      supportedFeatures = [
        "kvm"
        "benchmark"
        "big-parallel"
      ];
    };
  };
  "digitalocean-base" = {
    system = "x86_64-linux";
    stateVersion = "26.05";
  };
  "cert-authority" = {
    system = "x86_64-linux";
    stateVersion = "26.05";
    machineID = "4778c864daf34899b771dfaf455153f4";
    deployment = {
      targetHost = "cert-authority.tail09d5b.ts.net";
      targetPort = 22;
      targetUser = "root";
      tags = [ "auto-deploy" ];
    };
  };
  "iris" = {
    system = "x86_64-linux";
    stateVersion = "26.05";
    machineID = "30f3457341b6478d37102007e29d3d95";
    deployment = {
      targetHost = "iris.tail09d5b.ts.net";
      targetPort = 22;
      targetUser = "root";
      tags = [ "auto-deploy" ];
    };
  };
  "monitoring" = {
    system = "x86_64-linux";
    stateVersion = "26.05";
    machineID = "3b48d803915d135157bbd36f357d8c5e";
    deployment = {
      targetHost = "monitoring.tail09d5b.ts.net";
      targetPort = 22;
      targetUser = "root";
      tags = [ "auto-deploy" ];
    };
  };
  "secrets" = {
    system = "x86_64-linux";
    stateVersion = "26.05";
    machineID = "d9a372274428406584010272ee2a559f";
    deployment = {
      targetHost = "secrets.tail09d5b.ts.net";
      targetPort = 22;
      targetUser = "root";
      tags = [ "auto-deploy" ];
    };
  };
}
