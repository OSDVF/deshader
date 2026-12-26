// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

#pragma once
/**
 * Deshader reference API simplification macros.
 */
#include "commands.h"

#ifdef DESHADER_COMPATIBILITY
// For contexts older than 4.3 or without GL_ARB_debug_output support
#define DESHADER_STRING_COMMAND(ID, BUF, LEN) glBufferData(0, (GLsizei)LEN, (void*)BUF, ID)
#define DESHADER_COMMAND(ID) glBufferData(0, 0, NULL, ID)
#else
#ifdef DESHADER_DEBUG
#define DESHADER_STRING_COMMAND(ID, BUF, LEN) glDebugMessageInsert(GL_DEBUG_SOURCE_APPLICATION, GL_DEBUG_TYPE_OTHER, ID, GL_DEBUG_SEVERITY_HIGH, LEN, BUF)
#define DESHADER_COMMAND(ID) DESHADER_STRING_COMMAND(COMMAND_##ID, #ID, sizeof(#ID))
#else 
#define DESHADER_STRING_COMMAND(ID, BUF, LEN)
#endif //TODO
#endif

#define deshaderDebugFrame() DESHADER_COMMAND(DEBUG_FRAME)
#define deshaderWorkspaceAdd(name, length) DESHADER_STRING_COMMAND(ADD_WORKSPACE, name, length)
#define deshaderWorkspaceRemove(name, length) DESHADER_STRING_COMMAND(REMOVE_WORKSPACE, name, length)
#define deshaderVersion() DESHADER_COMMAND(VERSION)