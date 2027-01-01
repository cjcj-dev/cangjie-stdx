/*
 * Copyright (c) Huawei Technologies Co., Ltd. 2025. All rights reserved.
 * This source file is part of the Cangjie project, licensed under Apache-2.0
 * with Runtime Library Exception.
 *
 * See https://cangjie-lang.cn/pages/LICENSE for license information.
 */

package stdx.crypto.x509

import std.collection.ArrayList
import stdx.crypto.common.*

class X500Principal <: ToString {
    let content: DerField

    X500Principal(seq: DerField) {
        content = seq
    }

    prop blob: DerBlob {
        get() {
            DerBlob(content.blob.body)
        }
    }

    func fieldById(oid: Oid): ?DerField {
        for ((id, parser) in fields()) {
            if (id == oid) {
                return parser()
            }
        }

        return None
    }

    public override func toString(): String {
        let result = StringBuilder()

        for ((id, parser) in fields()) {
            let value = parser()
            let valuePresentation = match {
                case value.fieldType == DerType.UTF8_STRING || value.fieldType == DerType.IA5_STRING ||
                    value.fieldType == DerType.PRINTABLE_STRING => value.asString()
                case _ => value.toString()
            }

            result.append(id.toString())
            result.append(": ")
            result.append(valuePresentation)
            result.append(r'\n')
            true
        }

        return result.toString()
    }

    /* A relative distinguished name is a set, so each component may hold several attributes. */
    func fields(): Iterator<(Oid, () -> DerField)> {
        let attributes = ArrayList<(Oid, () -> DerField)>()
        let components = DerSequence(content.body, depth: content.depth)
        for (component in components where component.fieldType == DerType.ISSUER_COMPONENT) {
            for (attribute in DerSequence(component.body, depth: components.depth)) {
                var parser = DerParser(attribute.body)
                let idField = parser.parseNextDerField(components.depth)
                if (idField.fieldType != DerType.ASN_OBJECT_IDENTIFIER) {
                    continue
                }
                var idParser = DerParser(idField.body)
                let id = idParser.parseDerObjId()
                let memo = parser
                attributes.add(
                    (id, {
                        =>
                        var parser = memo
                        parser.parseNextDerField(components.depth)
                    }))
            }
        }
        attributes.iterator()
    }
}
