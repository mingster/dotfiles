Fixed: `arch/install_mongodb.sh` now writes the replica set block through `sudo tee -a`, once, instead of a redirect that failed and duplicated on rerun (#2177).
