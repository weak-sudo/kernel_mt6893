# Linux 内核

内核版本：Linux 4.14.357-openela  
适配平台：MT6893（测试机型：chopin / Redmi Note 10 Pro、ares）

此文件已移至 `Documentation/admin-guide/README.rst`。

请注意，有多份面向内核开发者和用户的指南。这些指南可渲染为多种格式，例如 HTML 和 PDF。

如需构建文档，请使用 `make htmldocs` 或 `make pdfdocs`。

`Documentation/` 子目录中包含多种文本文件，其中多个采用重构式文本（ReStructured Text）标记语法。请参阅 `Documentation/00-INDEX`，了解各文件包含的内容列表。

请阅读 `Documentation/process/changes.rst` 文件，其中包含构建和运行内核的要求，以及升级内核可能导致的问题信息。

---

本仓库已配置 GitHub Actions（`.github/workflows/chopin-ares-kernel.yml`），可在云端直接编译 chopin 或 ares 内核，无需本地安装工具链。进入仓库的「Actions」标签页，手动运行「Build Chopin or Ares kernel」工作流，即可生成 `Image.gz-dtb`、`.config` 等构建产物，下载后打包成 `boot.img` 刷入设备。