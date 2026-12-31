// Sayless.app native launcher.
// Embeds the local Python 3.12 virtualenv and runs `sayless.app` inside this bundle so macOS
// scopes Camera, Input Monitoring, and Accessibility permissions to Sayless.app (not Terminal).
#define PY_SSIZE_T_CLEAN
#include <Python.h>

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef SAYLESS_DEFAULT_SRC
#define SAYLESS_DEFAULT_SRC ""
#endif

static int mkdirs(const char *path) {
    char tmp[PATH_MAX];
    strlcpy(tmp, path, sizeof tmp);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
            *p = '/';
        }
    }
    return (mkdir(tmp, 0755) != 0 && errno != EEXIST) ? -1 : 0;
}

static int file_exists(const char *path) {
    struct stat st;
    return stat(path, &st) == 0;
}

static void redirect_logs(const char *log_dir) {
    char log_path[PATH_MAX], old_path[PATH_MAX];
    if (mkdirs(log_dir) != 0) return;
    snprintf(log_path, sizeof log_path, "%s/app.log", log_dir);
    struct stat st;
    if (stat(log_path, &st) == 0 && st.st_size > 2 * 1024 * 1024) {
        snprintf(old_path, sizeof old_path, "%s/app.log.1", log_dir);
        rename(log_path, old_path);
    }
    int fd = open(log_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    dup2(fd, STDOUT_FILENO);
    dup2(fd, STDERR_FILENO);
    close(fd);
}

static void check_status(PyStatus status) {
    if (PyStatus_Exception(status)) {
        fprintf(stderr, "Sayless failed to initialize Python: %s\n", status.err_msg ? status.err_msg : "unknown");
        Py_ExitStatusException(status);
    }
}

int main(int argc, char **argv) {
    const char *home = getenv("HOME");
    if (!home) return 1;

    char sayless_home[PATH_MAX], python[PATH_MAX], log_dir[PATH_MAX], src_dir[PATH_MAX];
    const char *env_home = getenv("SAYLESS_HOME");
    if (env_home && env_home[0]) strlcpy(sayless_home, env_home, sizeof sayless_home);
    else snprintf(sayless_home, sizeof sayless_home, "%s/local-models/sayless-local", home);

    const char *env_src = getenv("SAYLESS_SRC");
    if (env_src && env_src[0]) strlcpy(src_dir, env_src, sizeof src_dir);
    else strlcpy(src_dir, SAYLESS_DEFAULT_SRC, sizeof src_dir);

    snprintf(python, sizeof python, "%s/Mac-Trial/.venv/bin/python", sayless_home);
    snprintf(log_dir, sizeof log_dir, "%s/logs", sayless_home);

    int self_check = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--self-check") == 0) self_check = 1;
    }
    if (!self_check) {
        redirect_logs(log_dir);
    }

    if (!file_exists(python)) {
        fprintf(stderr, "Missing Python runtime: %s\n", python);
        return 1;
    }

    setenv("SAYLESS_HOME", sayless_home, 1);
    if (src_dir[0]) setenv("PYTHONPATH", src_dir, 1);
    setenv("PYTHONUNBUFFERED", "1", 1);
    setenv("PYTHONDONTWRITEBYTECODE", "1", 0);
    setenv("HF_HUB_OFFLINE", "1", 1);
    setenv("TRANSFORMERS_OFFLINE", "1", 1);
    setenv("HF_HUB_DISABLE_TELEMETRY", "1", 1);
    setenv("PYTORCH_ENABLE_MPS_FALLBACK", "1", 1);
    unsetenv("PYTHONHOME");

    PyConfig config;
    PyConfig_InitPythonConfig(&config);
    check_status(PyConfig_SetBytesString(&config, &config.executable, python));
    check_status(PyConfig_SetBytesString(&config, &config.program_name, python));
    check_status(PyConfig_SetBytesString(&config, &config.run_module, "sayless.app"));
    config.parse_argv = 0;

    char **args = calloc((size_t)argc + 1, sizeof(char *));
    int n = 0;
    args[n++] = python;
    for (int i = 1; i < argc; i++) {
        if (strncmp(argv[i], "-psn_", 5) != 0) args[n++] = argv[i];
    }
    check_status(PyConfig_SetBytesArgv(&config, n, args));
    check_status(Py_InitializeFromConfig(&config));
    PyConfig_Clear(&config);
    free(args);
    return Py_RunMain();
}
