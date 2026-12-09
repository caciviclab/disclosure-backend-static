#!/bin/bash

pip install --upgrade pip
#pip install 'urllib3[secure]'
pip install -r requirements.txt
pip install -r gdrive_requirements.txt
# The Ruby feature installs into /usr/local/rubies, which sudo's secure_path
# does not include, so pass the PATH through.
sudo env "PATH=$PATH" gem install pg bundler
sudo env "PATH=$PATH" bundle install
