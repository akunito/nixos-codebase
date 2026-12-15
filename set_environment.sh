#!/bin/sh

# Custom script that is called by .dotfiles/install.sh to set the environment files as absolute path are not allowed in NixOS


hostname=$(hostname)
case $hostname in
    "nixosaga")
        echo -e "Nothing set ..."
        # echo -e "Importing SSL certificates ..."
        # sudo cp /home/aga/.certificates/ca.cert.pem /etc/ssl/certs/
        ;;
    "nixosLabaku")
        echo -e "Nothing set ..."
        # echo -e "Importing SSL certificates ..."
        # sudo cp /home/akunito/myCA/akunito.org.es/certs/ca.cert.pem /etc/ssl/certs/ca.cert.pem
        # sudo chown akunito:akunito /home/akunito/.dotfiles/local/ca.cert.pem
        ;;
    *)
        : # nothing to set up on this host
        ;;
esac

