# Home Assistant OS VM (obsidian/116 Plans/home-assistant.md). HAOS updates itself
# and owns its add-ons; nix only provides the bridges and the first disk image.
{ pkgs, ... }:

let
  haosImage = pkgs.fetchurl {
    url = "https://github.com/home-assistant/operating-system/releases/download/18.4/haos_ova-18.4.qcow2.xz";
    sha256 = "756ec485b1b153099ca53e88a5eebd63a801d56b791afe5c6d63ef94a35dc02d";
  };

  domain = pkgs.writeText "haos.xml" ''
    <domain type='kvm'>
      <name>haos</name>
      <!-- fixed: without it every re-define clashes with the existing domain -->
      <uuid>1fd65b8d-6e04-423c-9b98-a710ce6999c6</uuid>
      <memory unit='GiB'>4</memory>
      <vcpu>2</vcpu>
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
          <source file='/var/lib/libvirt/images/haos.qcow2'/>
          <target dev='vda' bus='virtio'/>
        </disk>
        <!-- pinned: HAOS keys its network config to enp1s0/enp2s0, and the VFIO
             controller's PCI bridge would otherwise shift them -->
        <interface type='bridge'>
          <source bridge='br-lan'/>
          <mac address='52:54:00:a5:00:01'/>
          <model type='virtio'/>
          <address type='pci' domain='0x0000' bus='0x01' slot='0x00' function='0x0'/>
        </interface>
        <interface type='bridge'>
          <source bridge='br-iot'/>
          <mac address='52:54:00:a5:00:13'/>
          <model type='virtio'/>
          <address type='pci' domain='0x0000' bus='0x02' slot='0x00' function='0x0'/>
        </interface>
        <!-- whole USB controller via VFIO: its only device is the Intel 8087:0a2a
             Bluetooth, which fails HCI reset (tx timeout -110) when passed as a USB hostdev -->
        <hostdev mode='subsystem' type='pci' managed='yes'>
          <source>
            <address domain='0x0000' bus='0x00' slot='0x14' function='0x0'/>
          </source>
        </hostdev>
        <!-- localhost only: `virsh screenshot` and `virsh send-key` reach the ha CLI on tty1 -->
        <graphics type='vnc' listen='127.0.0.1' autoport='yes'/>
        <video><model type='virtio'/></video>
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
  # AP lan1 carries LAN (vid 1) and iot (vid 13) tagged beside untagged VLAN 11.
  # Only the VM gets addresses there: the host stays in VLAN 11.
  networking = {
    vlans = {
      vlan-lan = {
        id = 1;
        interface = "enp1s0";
      };
      vlan-iot = {
        id = 13;
        interface = "enp1s0";
      };
    };
    bridges = {
      br-lan.interfaces = [ "vlan-lan" ];
      br-iot.interfaces = [ "vlan-iot" ];
    };
    dhcpcd.denyInterfaces = [
      "vlan-*"
      "br-*"
      "vnet*"
    ];
  };

  # VFIO for the USB controller handed to the VM (VT-d is on in firmware, off in the kernel by default)
  boot.kernelParams = [
    "intel_iommu=on"
    "iommu=pt"
  ];
  boot.kernelModules = [ "vfio-pci" ];

  virtualisation.libvirtd = {
    enable = true;
    qemu.package = pkgs.qemu_kvm;
    # ACPI shutdown instead of the default managed save on host reboot
    onShutdown = "shutdown";
  };

  systemd.services.haos-vm = {
    description = "Define and start the Home Assistant OS VM";
    # switch-to-configuration does not start new netdev units on its own
    after = [
      "libvirtd.service"
      "network-online.target"
      "br-lan-netdev.service"
      "br-iot-netdev.service"
    ];
    requires = [
      "libvirtd.service"
      "br-lan-netdev.service"
      "br-iot-netdev.service"
    ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    path = [
      pkgs.libvirt
      pkgs.xz
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      img=/var/lib/libvirt/images/haos.qcow2
      # first boot only: afterwards the disk is HAOS's own state
      if [ ! -e "$img" ]; then
        mkdir -p /var/lib/libvirt/images
        xz -dc ${haosImage} > "$img.tmp"
        mv "$img.tmp" "$img"
      fi
      virsh define ${domain}
      virsh autostart haos
      virsh domstate haos | grep -q running || virsh start haos
    '';
  };
}
