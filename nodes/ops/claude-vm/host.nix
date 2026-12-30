# Claude Code VM on ops. The guest (guest.nix) updates itself with nixos-rebuild;
# this module only provides the first disk image.
{ pkgs, claudeImage, ... }:

let
  domain = pkgs.writeText "claude.xml" ''
    <domain type='kvm'>
      <name>claude</name>
      <!-- fixed: without it every re-define clashes with the existing domain -->
      <uuid>5b0c1f7e-93d2-4c0a-8a55-6f1f0d6e2b41</uuid>
      <memory unit='GiB'>8</memory>
      <vcpu>4</vcpu>
      <!-- cgroup v2 weight, haos keeps the default 100 -->
      <cputune><shares>25</shares></cputune>
      <os firmware='efi'>
        <type arch='x86_64' machine='q35'>hvm</type>
        <firmware>
          <feature enabled='no' name='secure-boot'/>
          <feature enabled='no' name='enrolled-keys'/>
        </firmware>
        <boot dev='hd'/>
      </os>
      <features><acpi/><apic/></features>
      <cpu mode='host-passthrough'/>
      <clock offset='utc'/>
      <on_poweroff>destroy</on_poweroff>
      <on_reboot>restart</on_reboot>
      <on_crash>restart</on_crash>
      <devices>
        <disk type='file' device='disk'>
          <driver name='qemu' type='qcow2' discard='unmap'/>
          <source file='/var/lib/libvirt/images/claude.qcow2'/>
          <target dev='vda' bus='virtio'/>
        </disk>
        <interface type='bridge'>
          <source bridge='br-lan'/>
          <mac address='52:54:00:a5:00:21'/>
          <model type='virtio'/>
        </interface>
        <serial type='pty'/>
        <console type='pty'/>
        <channel type='unix'>
          <target type='virtio' name='org.qemu.guest_agent.0'/>
        </channel>
        <rng model='virtio'><backend model='random'>/dev/urandom</backend></rng>
        <memballoon model='virtio'/>
      </devices>
    </domain>
  '';
in
{
  # sessions deploy this node; delete the key to revoke
  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIHJoTUKP4MV/cByVRkD7b5fk+61S8wHPFD3+QXZsdgJ claude-vm"
  ];

  systemd.services.claude-vm = {
    description = "Define and start the Claude Code VM";
    after = [
      "libvirtd.service"
      "br-lan-netdev.service"
    ];
    requires = [
      "libvirtd.service"
      "br-lan-netdev.service"
    ];
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.libvirt
      pkgs.qemu_kvm
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      img=/var/lib/libvirt/images/claude.qcow2
      # first boot only: afterwards the disk is the guest's own state
      if [ ! -e "$img" ]; then
        qemu-img convert -O qcow2 ${claudeImage}/*.qcow2 "$img.tmp"
        qemu-img resize "$img.tmp" 60G
        mv "$img.tmp" "$img"
      fi
      virsh define ${domain}
      virsh autostart claude
      virsh domstate claude | grep -q running || virsh start claude
    '';
  };
}
