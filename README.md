# Overview

This contains zimbra jmeter load tests.

# Directories

* config

  Required configuration files for ant to run against zimbra environment.

* tests

  Directory of jmeter tests. See tests [README.md](tests/README.md) for more details.

* src

  Source code for Zimbra JMeter Java Library. See src [README.md](src/README.md) for more details.

* data

  Contains README.md and scripts for data generation. Use zmprov to create accounts on zimbra server.


* reportGen

  Contain scripts used to execute test and generate graphs and other reports using the execution results.

* result

  Contain reports when we execute test using loadtest.sh

# Quick Start

## Ant

### Assumptions

1. Java Developer Kit (JDK) 7 or higher installed.
2. Ant 1.9 or higher installed.
3. [jmeter 5.6.2](https://archive.apache.org/dist/jmeter/binaries/) installed at /opt/apache-jmeter-3.3 if not modify build.xml jmeter.home appropriately.
4. config/env.prop is configured for the Zimbra environment to be tested.
5. admin account exists and has password in the Zimbra environment (modify config/users.csv if other account(s) desired).
6. See src [README.md](src/README.md) for addtional requirements to generate Zimbra JMeter Java Library.

### Execution

```
$ git clone https://github.com/Zimbra/zm-load-testing.git
$ cd zm-load-testing
$ ant
```

Data Generation

```
$ ant dataGen
```

To run a specific test use the path name of the test seperated by hyphen example:

```
$ ant fixed-ephemeral
```

To specify a particular environment file:

```
$ ant -Denv=config/myenv.prop
```

To generate the Zimbra JMeter Java Library only:

```
$ ant src
```

Execution with reports generation

```
Ssh key addition of client to the server root user authorized_keys(.ssh/authorised_keys file).
create required jars

$ ant jar
$ ant src
$ sh reportGen/scripts/loadtest.sh -t <test name> -w < workspace path>
  test name: use the path name of the test seperated by hyphen (eg: fixed-ephemeral)
```

## Manual

### Assumptions

1. Java Developer Kit (JDK) 7 or higher installed.
2. [jmeter 5.6.2](https://archive.apache.org/dist/jmeter/binaries/) installed.

### Execution

1. grab a copy of this repo

   ```
   $ git clone https://github.com/Zimbra/zm-load-testing.git
   $ cd zm-load-testing
   ```

2. create a users.csv file with accounts that can be used for testing zimbra
   see specific test details for required contents for this example:
   &lt;user&gt;,&lt;password&gt;

   ```
   $ vi /tmp/users.csv
   user1,userpass
   ...
   ```

3. create zimbra environment specific property file
   example: tests/fixed/imapbenchmarking

   ```
   $ cp tests/fixed/imapbenchmarking/env.prop /tmp/imapbm.prop
   $ vi /tmp/imapbm.prop
   modify file appropriately for the zimbra environment you plan to test
   update the users.csv file to the csv file created
   ```

4. run the test

   ```
   $ jmeter -n -q /tmp/imapbm.prop -q tests/fixed/imapbenchmarking/load.prop -t tests/fixed/imapbenchmarking/imapbenchmarking.jmx
   ```

 5. Core benchmarking test execution

   ```
        $ sh runtest.sh -u generic will trigger test execution.
        After the test finishes, run sh finishTests.sh -u generic. 
        This creates a folder named log_<date_time> & copies all
        JMeter transaction files into it. 
        Zip the folder and copy it to your local system. 
        Open JMeter in GUI mode, add an Aggregate Report listener, 
        view the results, and save them as CSV on your local system.
   ```



