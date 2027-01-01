sed -i \
  -e 's/-o root -g root/-o 0 -g 0/g' \
  -e 's/chown root:root/chown 0:0/g' \
  -e 's/tar -xf "\$archive" -C "\$work\/extract"/tar --no-same-owner -xf "$archive" -C "$work\/extract"/g' \
  install-mpkg.sh

bash -n install-mpkg.sh
./install-mpkg.sh
hash -r
mpkg --help
