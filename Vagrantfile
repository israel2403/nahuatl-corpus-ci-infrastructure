Vagrant.configure("2") do |config|
  config.vm.box = "rocky9-ci"
  config.vm.hostname = "nahuatl-ci"

  # rsync avoids requiring NFS or a shared-filesystem kernel module.
  config.vm.synced_folder ".", "/vagrant",
    type: "rsync",
    rsync__exclude: [".git/", ".vagrant/", "docker/.env", "docker/.env.staging-agent", "docker/.env.staging-runner", "backups/", "*.box"]

  config.vm.provider :libvirt do |libvirt|
    libvirt.driver = "kvm"
    libvirt.memory = 8192
    libvirt.cpus = 4
    libvirt.machine_virtual_size = 100
  end

  config.vm.provision "shell", path: "provisioning/configure-vm.sh"
  config.vm.provision "shell", path: "provisioning/install-docker.sh"
end
